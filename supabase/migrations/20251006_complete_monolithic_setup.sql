-- ============================================================================
-- COMPLETE MONOLITHIC SETUP
-- Everything in one file: Payment + Auth + Security
-- ============================================================================
-- Purpose: Single migration to create entire database from scratch
-- Created: 2025-10-06
--
-- This migration includes:
-- - Payment System (PRP-015)
-- - User Authentication (PRP-016)
-- - Security Hardening (Feature 017)
--   - Rate limiting (brute force protection)
--   - OAuth CSRF protection
--   - Row Level Security (RLS)
--   - Audit logging
--   - Webhook retry
-- ============================================================================

-- Clean up any existing test user BEFORE transaction
-- (auth.users changes can't be rolled back, so do this first)
DELETE FROM auth.users WHERE email = 'test@example.com';

-- Wrap everything in a transaction - all or nothing
BEGIN;

-- Enable required extensions
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- ============================================================================
-- PART 1: PAYMENT SYSTEM TABLES
-- ============================================================================

-- Payment intents (24hr expiry)
CREATE TABLE IF NOT EXISTS payment_intents (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  template_user_id UUID NOT NULL REFERENCES auth.users(id),
  amount INTEGER NOT NULL CHECK (amount >= 100 AND amount <= 99999),
  currency TEXT NOT NULL DEFAULT 'usd' CHECK (currency IN ('usd', 'eur', 'gbp', 'cad', 'aud')),
  type TEXT NOT NULL CHECK (type IN ('one_time', 'recurring')),
  interval TEXT CHECK (interval IN ('month', 'year') OR interval IS NULL),
  description TEXT,
  customer_email TEXT NOT NULL,
  metadata JSONB DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  expires_at TIMESTAMPTZ NOT NULL DEFAULT (NOW() + INTERVAL '24 hours')
);

CREATE INDEX IF NOT EXISTS idx_payment_intents_customer_email ON payment_intents(customer_email);
CREATE INDEX IF NOT EXISTS idx_payment_intents_created_at ON payment_intents(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_payment_intents_user_id ON payment_intents(template_user_id);
CREATE INDEX IF NOT EXISTS idx_payment_intents_expires_at ON payment_intents(expires_at);

COMMENT ON TABLE payment_intents IS 'Customer payment intentions before provider redirect (24hr expiry)';

-- Payment results
CREATE TABLE IF NOT EXISTS payment_results (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  intent_id UUID NOT NULL REFERENCES payment_intents(id) ON DELETE CASCADE,
  provider TEXT NOT NULL CHECK (provider IN ('stripe', 'paypal', 'cashapp', 'chime')),
  transaction_id TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('pending', 'succeeded', 'failed', 'refunded')),
  charged_amount INTEGER,
  charged_currency TEXT,
  provider_fee INTEGER,
  webhook_verified BOOLEAN NOT NULL DEFAULT FALSE,
  verification_method TEXT CHECK (verification_method IN ('webhook', 'redirect') OR verification_method IS NULL),
  error_code TEXT,
  error_message TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_payment_results_intent_id ON payment_results(intent_id);
CREATE INDEX IF NOT EXISTS idx_payment_results_transaction_id ON payment_results(transaction_id);
CREATE INDEX IF NOT EXISTS idx_payment_results_status ON payment_results(status);
CREATE INDEX IF NOT EXISTS idx_payment_results_created_at ON payment_results(created_at DESC);

COMMENT ON TABLE payment_results IS 'Outcome of payment attempts with webhook verification';

-- Subscriptions
CREATE TABLE IF NOT EXISTS subscriptions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  template_user_id UUID NOT NULL REFERENCES auth.users(id),
  provider TEXT NOT NULL CHECK (provider IN ('stripe', 'paypal')),
  provider_subscription_id TEXT NOT NULL UNIQUE,
  customer_email TEXT NOT NULL,
  plan_amount INTEGER NOT NULL CHECK (plan_amount >= 100),
  plan_interval TEXT NOT NULL CHECK (plan_interval IN ('month', 'year')),
  status TEXT NOT NULL CHECK (status IN ('active', 'past_due', 'grace_period', 'canceled', 'expired')),
  current_period_start TEXT,
  current_period_end TEXT,
  next_billing_date TEXT,
  failed_payment_count INTEGER NOT NULL DEFAULT 0,
  retry_schedule JSONB DEFAULT '{"day_1": false, "day_3": false, "day_7": false}'::jsonb,
  grace_period_expires TEXT,
  canceled_at TIMESTAMPTZ,
  cancellation_reason TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_subscriptions_customer_email ON subscriptions(customer_email);
CREATE INDEX IF NOT EXISTS idx_subscriptions_status ON subscriptions(status);
CREATE INDEX IF NOT EXISTS idx_subscriptions_next_billing_date ON subscriptions(next_billing_date) WHERE status = 'active';
CREATE UNIQUE INDEX IF NOT EXISTS idx_subscriptions_provider_id ON subscriptions(provider, provider_subscription_id);

COMMENT ON TABLE subscriptions IS 'Recurring payment subscriptions';

-- Payment provider config
CREATE TABLE IF NOT EXISTS payment_provider_config (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  provider TEXT NOT NULL CHECK (provider IN ('stripe', 'paypal', 'cashapp', 'chime')),
  enabled BOOLEAN NOT NULL DEFAULT TRUE,
  config_status TEXT NOT NULL DEFAULT 'not_configured' CHECK (config_status IN ('not_configured', 'configured', 'invalid')),
  priority INTEGER NOT NULL DEFAULT 0,
  features JSONB DEFAULT '{"one_time": false, "recurring": false, "requires_consent": false}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE(provider)
);

CREATE INDEX IF NOT EXISTS idx_provider_config_enabled ON payment_provider_config(enabled, priority DESC);

COMMENT ON TABLE payment_provider_config IS 'Payment provider settings and failover';

-- Webhook events (with retry fields from Feature 017)
CREATE TABLE IF NOT EXISTS webhook_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  provider TEXT NOT NULL CHECK (provider IN ('stripe', 'paypal')),
  provider_event_id TEXT NOT NULL,
  event_type TEXT NOT NULL,
  event_data JSONB NOT NULL,
  signature TEXT NOT NULL,
  signature_verified BOOLEAN NOT NULL DEFAULT FALSE,
  processed BOOLEAN NOT NULL DEFAULT FALSE,
  processing_attempts INTEGER NOT NULL DEFAULT 0,
  processing_error TEXT,
  related_payment_id UUID REFERENCES payment_results(id),
  related_subscription_id UUID REFERENCES subscriptions(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  processed_at TIMESTAMPTZ,
  -- Feature 017: Webhook retry fields
  next_retry_at TIMESTAMPTZ,
  retry_count INTEGER NOT NULL DEFAULT 0,
  permanently_failed BOOLEAN NOT NULL DEFAULT FALSE,
  last_retry_at TIMESTAMPTZ
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_webhook_events_provider_event_id ON webhook_events(provider, provider_event_id);
CREATE INDEX IF NOT EXISTS idx_webhook_events_processed ON webhook_events(processed, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_webhook_events_event_type ON webhook_events(event_type);
CREATE INDEX IF NOT EXISTS idx_webhook_events_retry ON webhook_events(next_retry_at, permanently_failed) WHERE processed = FALSE AND permanently_failed = FALSE;
CREATE INDEX IF NOT EXISTS idx_webhook_events_failed ON webhook_events(permanently_failed, created_at DESC) WHERE permanently_failed = TRUE;

COMMENT ON TABLE webhook_events IS 'Webhook notifications with idempotency and retry';

-- ============================================================================
-- PART 2: AUTHENTICATION TABLES
-- ============================================================================

-- User profiles
CREATE TABLE IF NOT EXISTS user_profiles (
  id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  username TEXT UNIQUE CHECK (length(username) >= 3 AND length(username) <= 30),
  display_name TEXT CHECK (length(display_name) <= 100),
  avatar_url TEXT,
  bio TEXT CHECK (length(bio) <= 500),
  welcome_message_sent BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_user_profiles_username ON user_profiles(username);
CREATE INDEX IF NOT EXISTS idx_user_profiles_updated_at ON user_profiles(updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_user_profiles_welcome_pending ON user_profiles(id) WHERE welcome_message_sent = FALSE;

COMMENT ON TABLE user_profiles IS 'User profile information 1:1 with auth.users';

-- Auth audit logs (90-day retention)
CREATE TABLE IF NOT EXISTS auth_audit_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID REFERENCES auth.users(id) ON DELETE CASCADE,
  event_type TEXT NOT NULL CHECK (event_type IN (
    'sign_up',
    'sign_in', 'sign_in_success', 'sign_in_failed',
    'sign_out',
    'password_change', 'password_reset_request', 'password_reset_complete',
    'email_verification', 'email_verification_sent', 'email_verification_complete',
    'token_refresh',
    'account_delete',
    'oauth_link', 'oauth_unlink'
  )),
  event_data JSONB,
  ip_address INET,
  user_agent TEXT CHECK (length(user_agent) <= 500),
  success BOOLEAN NOT NULL DEFAULT TRUE,
  error_message TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_auth_audit_logs_user_id ON auth_audit_logs(user_id);
CREATE INDEX IF NOT EXISTS idx_auth_audit_logs_event_type ON auth_audit_logs(event_type);
CREATE INDEX IF NOT EXISTS idx_auth_audit_logs_created_at ON auth_audit_logs(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_auth_audit_logs_ip_address ON auth_audit_logs(ip_address);
CREATE INDEX IF NOT EXISTS idx_audit_logs_user_event ON auth_audit_logs(user_id, event_type, created_at DESC);

COMMENT ON TABLE auth_audit_logs IS 'Security audit trail for all auth events (90-day retention)';

-- ============================================================================
-- PART 3: SECURITY TABLES (Feature 017)
-- ============================================================================

-- Rate limiting (brute force protection)
CREATE TABLE IF NOT EXISTS rate_limit_attempts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  identifier TEXT NOT NULL,  -- Email or IP
  attempt_type TEXT NOT NULL CHECK (attempt_type IN ('sign_in', 'sign_up', 'password_reset')),
  ip_address INET,
  user_agent TEXT,
  window_start TIMESTAMPTZ NOT NULL DEFAULT now(),
  attempt_count INTEGER NOT NULL DEFAULT 1,
  locked_until TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_rate_limit_identifier ON rate_limit_attempts(identifier, attempt_type);
CREATE INDEX IF NOT EXISTS idx_rate_limit_window ON rate_limit_attempts(window_start);
CREATE INDEX IF NOT EXISTS idx_rate_limit_locked ON rate_limit_attempts(locked_until) WHERE locked_until IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS idx_rate_limit_unique ON rate_limit_attempts(identifier, attempt_type);

COMMENT ON TABLE rate_limit_attempts IS 'Server-side rate limiting - prevents brute force';

-- Enable RLS on rate_limit_attempts (system-managed, service role only)
ALTER TABLE rate_limit_attempts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Service role only access" ON rate_limit_attempts;
CREATE POLICY "Service role only access" ON rate_limit_attempts
  FOR ALL
  USING (false);

COMMENT ON POLICY "Service role only access" ON rate_limit_attempts IS
  'Rate limiting data is system-managed. Only service role can access.';

-- ============================================================================
-- PART 4: FUNCTIONS
-- ============================================================================

-- Update timestamp function
CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$;

-- Auto-create user profile on signup
-- Reads requested_role from signup metadata (email path). Admin is never
-- self-assignable; falls back to 'worker' for NULL/invalid/'admin'.
CREATE OR REPLACE FUNCTION create_user_profile()
RETURNS TRIGGER
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
DECLARE
  v_role TEXT;
BEGIN
  -- Read requested_role from signup metadata. Admin is never self-assignable.
  v_role := NEW.raw_user_meta_data->>'requested_role';
  IF v_role IS NULL OR v_role NOT IN ('worker', 'employer') THEN
    v_role := 'worker';
  END IF;

  INSERT INTO public.user_profiles (id, role, created_at, updated_at)
  VALUES (NEW.id, v_role, NOW(), NOW())
  ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
EXCEPTION
  WHEN OTHERS THEN
    RAISE WARNING 'Failed to create user profile for %: %', NEW.id, SQLERRM;
    RETURN NEW;
END;
$$;

-- Cleanup old audit logs (90 days)
-- Drop first to handle return-type changes idempotently
DROP FUNCTION IF EXISTS cleanup_old_audit_logs();
CREATE OR REPLACE FUNCTION cleanup_old_audit_logs()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    DELETE FROM auth_audit_logs WHERE created_at < NOW() - INTERVAL '90 days';
END;
$$;

-- Rate limiting check (Feature 017)
CREATE OR REPLACE FUNCTION check_rate_limit(
  p_identifier TEXT,
  p_attempt_type TEXT,
  p_ip_address INET DEFAULT NULL
)
RETURNS JSON
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_record rate_limit_attempts%ROWTYPE;
  v_max_attempts INTEGER := 5;
  v_window_minutes INTEGER := 15;
  v_now TIMESTAMPTZ := now();
BEGIN
  SELECT * INTO v_record
  FROM rate_limit_attempts
  WHERE identifier = p_identifier AND attempt_type = p_attempt_type
  FOR UPDATE SKIP LOCKED;

  IF v_record.locked_until IS NOT NULL AND v_record.locked_until > v_now THEN
    RETURN json_build_object('allowed', FALSE, 'remaining', 0, 'locked_until', v_record.locked_until, 'reason', 'rate_limited');
  END IF;

  IF v_record.id IS NULL OR (v_now - v_record.window_start) > (v_window_minutes || ' minutes')::INTERVAL THEN
    INSERT INTO rate_limit_attempts (identifier, attempt_type, ip_address, window_start, attempt_count)
    VALUES (p_identifier, p_attempt_type, p_ip_address, v_now, 0)
    ON CONFLICT (identifier, attempt_type) DO UPDATE
      SET window_start = v_now, attempt_count = 0, locked_until = NULL, updated_at = v_now;
    RETURN json_build_object('allowed', TRUE, 'remaining', v_max_attempts, 'locked_until', NULL);
  END IF;

  IF v_record.attempt_count < v_max_attempts THEN
    RETURN json_build_object('allowed', TRUE, 'remaining', v_max_attempts - v_record.attempt_count, 'locked_until', NULL);
  ELSE
    UPDATE rate_limit_attempts
    SET locked_until = v_now + (v_window_minutes || ' minutes')::INTERVAL, updated_at = v_now
    WHERE identifier = p_identifier AND attempt_type = p_attempt_type;
    RETURN json_build_object('allowed', FALSE, 'remaining', 0, 'locked_until', v_now + (v_window_minutes || ' minutes')::INTERVAL, 'reason', 'rate_limited');
  END IF;
END;
$$;

-- Record failed auth attempt (Feature 017)
CREATE OR REPLACE FUNCTION record_failed_attempt(
  p_identifier TEXT,
  p_attempt_type TEXT,
  p_ip_address INET DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE rate_limit_attempts
  SET attempt_count = attempt_count + 1, updated_at = now(), ip_address = COALESCE(p_ip_address, ip_address)
  WHERE identifier = p_identifier AND attempt_type = p_attempt_type;

  IF NOT FOUND THEN
    INSERT INTO rate_limit_attempts (identifier, attempt_type, ip_address, attempt_count)
    VALUES (p_identifier, p_attempt_type, p_ip_address, 1)
    ON CONFLICT (identifier, attempt_type) DO UPDATE
      SET attempt_count = rate_limit_attempts.attempt_count + 1, updated_at = now();
  END IF;
END;
$$;

-- ============================================================================
-- PART 5: TRIGGERS
-- ============================================================================

DROP TRIGGER IF EXISTS update_user_profiles_updated_at ON user_profiles;
CREATE TRIGGER update_user_profiles_updated_at
    BEFORE UPDATE ON user_profiles
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
    AFTER INSERT ON auth.users
    FOR EACH ROW
    EXECUTE FUNCTION create_user_profile();

-- ============================================================================
-- PART 6: STORAGE BUCKETS (Feature 022: Avatar Upload)
-- ============================================================================

-- Create avatars bucket for user profile pictures
-- Note: public, file_size_limit, allowed_mime_types columns not available in this Supabase version
INSERT INTO storage.buckets (id, name)
VALUES ('avatars', 'avatars')
ON CONFLICT (id) DO NOTHING;                         -- Idempotent

-- Avatars are read through the public object URL (getPublicUrl), which only
-- serves buckets flagged public. Hosted projects have the flag set; a fresh
-- local stack does not, so every avatar fell back to initials. Set it when
-- the column exists (the note above says some versions lack it).
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'storage' AND table_name = 'buckets'
      AND column_name = 'public'
  ) THEN
    EXECUTE 'UPDATE storage.buckets SET public = true WHERE id = ''avatars''';
  END IF;
END $$;

-- Drop existing avatar policies (for clean re-run)
DROP POLICY IF EXISTS "Users can upload own avatar" ON storage.objects;
DROP POLICY IF EXISTS "Users can update own avatar" ON storage.objects;
DROP POLICY IF EXISTS "Users can delete own avatar" ON storage.objects;
DROP POLICY IF EXISTS "Anyone can view avatars" ON storage.objects;

-- Avatar RLS Policy 1: INSERT - Users can upload own avatar
CREATE POLICY "Users can upload own avatar"
ON storage.objects FOR INSERT
TO authenticated
WITH CHECK (
  bucket_id = 'avatars' AND
  auth.uid()::text = (storage.foldername(name))[1]
);

-- Avatar RLS Policy 2: UPDATE - Users can update own avatar
CREATE POLICY "Users can update own avatar"
ON storage.objects FOR UPDATE
TO authenticated
USING (
  bucket_id = 'avatars' AND
  auth.uid()::text = (storage.foldername(name))[1]
);

-- Avatar RLS Policy 3: DELETE - Users can delete own avatar
CREATE POLICY "Users can delete own avatar"
ON storage.objects FOR DELETE
TO authenticated
USING (
  bucket_id = 'avatars' AND
  auth.uid()::text = (storage.foldername(name))[1]
);

-- Avatar RLS Policy 4: SELECT - Anyone can view avatars (public read)
CREATE POLICY "Anyone can view avatars"
ON storage.objects FOR SELECT
TO public
USING (bucket_id = 'avatars');

-- ============================================================================
-- PART 7: ROW LEVEL SECURITY (RLS) POLICIES
-- ============================================================================

-- Enable RLS on all tables
ALTER TABLE payment_intents ENABLE ROW LEVEL SECURITY;
ALTER TABLE payment_results ENABLE ROW LEVEL SECURITY;
ALTER TABLE subscriptions ENABLE ROW LEVEL SECURITY;
ALTER TABLE webhook_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE payment_provider_config ENABLE ROW LEVEL SECURITY;
ALTER TABLE user_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE auth_audit_logs ENABLE ROW LEVEL SECURITY;

-- Payment intents (Feature 017: Stricter policies)
DROP POLICY IF EXISTS "Users can view own payment intents" ON payment_intents;
CREATE POLICY "Users can view own payment intents" ON payment_intents
  FOR SELECT USING (auth.uid() = template_user_id);

DROP POLICY IF EXISTS "Users can create own payment intents" ON payment_intents;
CREATE POLICY "Users can create own payment intents" ON payment_intents
  FOR INSERT WITH CHECK (auth.uid() = template_user_id);

DROP POLICY IF EXISTS "Payment intents are immutable" ON payment_intents;
CREATE POLICY "Payment intents are immutable" ON payment_intents
  FOR UPDATE USING (false);

DROP POLICY IF EXISTS "Payment intents cannot be deleted by users" ON payment_intents;
CREATE POLICY "Payment intents cannot be deleted by users" ON payment_intents
  FOR DELETE USING (false);

-- Payment results (Feature 017: Stricter policies)
DROP POLICY IF EXISTS "Users can view own payment results" ON payment_results;
CREATE POLICY "Users can view own payment results" ON payment_results
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM payment_intents
      WHERE payment_intents.id = payment_results.intent_id
      AND payment_intents.template_user_id = auth.uid()
    )
  );

DROP POLICY IF EXISTS "Service role can insert payment results" ON payment_results;
CREATE POLICY "Service role can insert payment results" ON payment_results
  FOR INSERT TO service_role WITH CHECK (true);

DROP POLICY IF EXISTS "Payment results are immutable" ON payment_results;
CREATE POLICY "Payment results are immutable" ON payment_results
  FOR UPDATE USING (false);

DROP POLICY IF EXISTS "Payment results cannot be deleted by users" ON payment_results;
CREATE POLICY "Payment results cannot be deleted by users" ON payment_results
  FOR DELETE USING (false);

-- Subscriptions
DROP POLICY IF EXISTS "Users view own subscriptions" ON subscriptions;
CREATE POLICY "Users view own subscriptions" ON subscriptions
  FOR SELECT USING (auth.uid() = template_user_id);

DROP POLICY IF EXISTS "Users create own subscriptions" ON subscriptions;
CREATE POLICY "Users create own subscriptions" ON subscriptions
  FOR INSERT WITH CHECK (auth.uid() = template_user_id);

DROP POLICY IF EXISTS "Users update own subscriptions" ON subscriptions;
CREATE POLICY "Users update own subscriptions" ON subscriptions
  FOR UPDATE USING (auth.uid() = template_user_id);

-- Webhook events
--
-- These are named "Service ..." but had no TO clause, so they applied to
-- PUBLIC — which includes `anon`. Supabase grants ALL on every table in this
-- schema to anon and authenticated by default, so RLS is the only gate, and an
-- unconditional WITH CHECK (true) meant an UNAUTHENTICATED request could insert
-- webhook_events rows, including `signature_verified: true`.
--
-- That is not just noise: stripe-webhook/index.ts uses this table as its
-- IDEMPOTENCY LEDGER. It looks up (provider, provider_event_id) and, on a hit,
-- returns "already processed" without fulfilling. Pre-inserted rows therefore
-- suppress real payments.
--
-- Only Edge Functions write here, and they use the service role key.
DROP POLICY IF EXISTS "Service creates webhook events" ON webhook_events;
CREATE POLICY "Service creates webhook events" ON webhook_events
  FOR INSERT TO service_role WITH CHECK (true);

DROP POLICY IF EXISTS "Service updates webhook events" ON webhook_events;
CREATE POLICY "Service updates webhook events" ON webhook_events
  FOR UPDATE TO service_role USING (true) WITH CHECK (true);

-- Payment provider config
DROP POLICY IF EXISTS "Users view provider config" ON payment_provider_config;
CREATE POLICY "Users view provider config" ON payment_provider_config
  FOR SELECT USING (true);

-- User profiles
-- Note: "Users view own profile" provides full access to own profile
DROP POLICY IF EXISTS "Users view own profile" ON user_profiles;
CREATE POLICY "Users view own profile" ON user_profiles
  FOR SELECT USING (auth.uid() = id);

-- Note: "Authenticated users can search profiles" enables Feature 023 friend search
-- Users can view public profile fields (username, display_name, avatar_url) to find friends
DROP POLICY IF EXISTS "Authenticated users can search profiles" ON user_profiles;
CREATE POLICY "Authenticated users can search profiles" ON user_profiles
  FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "Users update own profile" ON user_profiles;
CREATE POLICY "Users update own profile" ON user_profiles
  FOR UPDATE USING (auth.uid() = id) WITH CHECK (auth.uid() = id);

-- Scoped to service_role. Without a TO clause this applied to PUBLIC, letting
-- an unauthenticated caller insert user_profiles rows (in practice the FK to
-- auth.users blocked forged ids, but the policy was still wider than intended).
-- The normal signup path is the create_user_profile trigger, which is
-- SECURITY DEFINER and unaffected; client upserts use "Users insert own
-- profile" below.
DROP POLICY IF EXISTS "Service creates profiles" ON user_profiles;
CREATE POLICY "Service creates profiles" ON user_profiles
  FOR INSERT TO service_role WITH CHECK (true);

-- Allow users to insert their own profile (needed for upsert operations)
DROP POLICY IF EXISTS "Users insert own profile" ON user_profiles;
CREATE POLICY "Users insert own profile" ON user_profiles
  FOR INSERT WITH CHECK (auth.uid() = id);

-- Auth audit logs (Feature 017)
DROP POLICY IF EXISTS "Users can view own audit logs" ON auth_audit_logs;
CREATE POLICY "Users can view own audit logs" ON auth_audit_logs
  FOR SELECT USING (auth.uid() = user_id);

-- Anti-forgery clause. This cannot be narrowed to service_role: the client
-- writes here directly (src/lib/auth/audit-logger.ts), including for events
-- that happen BEFORE a session exists — a failed sign-in has no auth.uid().
--
-- What it must prevent is one account writing audit entries attributed to
-- ANOTHER account. Previously WITH CHECK (true) applied to PUBLIC, so any
-- unauthenticated caller could forge "sign_in success" rows against any
-- user_id — poisoning the very table you would use to investigate a breach.
--
-- So: you may log for yourself, or anonymously, and never as someone else.
DROP POLICY IF EXISTS "Service role can insert audit logs" ON auth_audit_logs;
CREATE POLICY "Service role can insert audit logs" ON auth_audit_logs
  FOR INSERT WITH CHECK (user_id IS NULL OR user_id = auth.uid());

-- ============================================================================
-- PART 7: GRANT PERMISSIONS
-- ============================================================================

-- Authenticated users
GRANT SELECT, INSERT, UPDATE ON payment_intents TO authenticated;
GRANT SELECT ON payment_results TO authenticated;
GRANT SELECT, INSERT, UPDATE ON subscriptions TO authenticated;
GRANT SELECT ON payment_provider_config TO authenticated;
-- user_profiles: column-scoped writes.
--
-- RLS is ROW-level. The "Users update own profile" policy correctly confines a
-- user to their own row, and says nothing about which COLUMNS of that row they
-- may write. Column authorization is the GRANT's job.
--
-- With a blanket `GRANT ... UPDATE ON user_profiles`, is_admin and role are
-- ordinary columns on the user's own row, so any authenticated user could run
--   .update({ is_admin: true }).eq('id', <their own id>)
-- and become an administrator. Enumerating the writable columns is what
-- actually prevents that; the guard trigger below is defence in depth.
--
-- role is changed only through set_own_role(), which is SECURITY DEFINER and
-- refuses 'admin'. metro_area_id is assigned only by assign_user_metro_area().
-- Both are SECURITY DEFINER and so are unaffected by these grants.
REVOKE UPDATE, INSERT ON user_profiles FROM authenticated;
GRANT SELECT ON user_profiles TO authenticated;
GRANT INSERT (id, username, display_name, avatar_url, bio) ON user_profiles TO authenticated;
GRANT UPDATE (username, display_name, avatar_url, bio, welcome_message_sent, updated_at) ON user_profiles TO authenticated;
GRANT SELECT, INSERT ON auth_audit_logs TO authenticated;

-- Service role (full access)
GRANT ALL ON payment_intents TO service_role;
GRANT ALL ON payment_results TO service_role;
GRANT ALL ON subscriptions TO service_role;
GRANT ALL ON webhook_events TO service_role;
GRANT ALL ON payment_provider_config TO service_role;
GRANT ALL ON user_profiles TO service_role;
GRANT ALL ON auth_audit_logs TO service_role;

-- ============================================================================
-- PART 8: SEED TEST USER (Primary)
-- ============================================================================
-- Creates: test@example.com / TestPassword123!
-- Email is already confirmed (bypasses verification requirement)
-- Note: User was deleted at start of script for idempotency

-- Create the user in auth.users with confirmed email
INSERT INTO auth.users (
  id,
  instance_id,
  email,
  encrypted_password,
  email_confirmed_at,
  created_at,
  updated_at,
  raw_app_meta_data,
  raw_user_meta_data,
  is_super_admin,
  role,
  aud,
  confirmation_token,
  recovery_token,
  email_change_token_new,
  email_change
)
VALUES (
  gen_random_uuid(),
  '00000000-0000-0000-0000-000000000000',
  'test@example.com',
  crypt('TestPassword123!', gen_salt('bf')),  -- Hashed password using bcrypt
  now(),  -- Email already confirmed
  now(),
  now(),
  '{"provider":"email","providers":["email"]}',
  '{}',
  false,
  'authenticated',
  'authenticated',
  '',
  '',
  '',
  ''
);

-- Create identity record (required for Supabase Auth)
INSERT INTO auth.identities (
  provider_id,
  id,
  user_id,
  identity_data,
  provider,
  last_sign_in_at,
  created_at,
  updated_at
)
SELECT
  id,
  gen_random_uuid(),
  id,
  jsonb_build_object('sub', id::text, 'email', email),
  'email',
  now(),
  now(),
  now()
FROM auth.users
WHERE email = 'test@example.com';

-- ============================================================================
-- PART 9: USER MESSAGING SYSTEM (PRP-023)
-- ============================================================================
-- End-to-end encrypted messaging with friend requests
-- Features: Zero-knowledge E2E encryption, real-time delivery, typing indicators
-- Tables: 6 (user_connections, conversations, messages, user_encryption_keys, conversation_keys, typing_indicators)

-- Table 1: user_connections (Friend requests)
CREATE TABLE IF NOT EXISTS user_connections (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  requester_id UUID NOT NULL REFERENCES user_profiles(id) ON DELETE CASCADE,
  addressee_id UUID NOT NULL REFERENCES user_profiles(id) ON DELETE CASCADE,
  status TEXT NOT NULL CHECK (status IN ('pending', 'accepted', 'blocked', 'declined')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT no_self_connection CHECK (requester_id != addressee_id),
  CONSTRAINT unique_connection UNIQUE (requester_id, addressee_id)
);

CREATE INDEX IF NOT EXISTS idx_user_connections_requester ON user_connections(requester_id, status);
CREATE INDEX IF NOT EXISTS idx_user_connections_addressee ON user_connections(addressee_id, status);
CREATE INDEX IF NOT EXISTS idx_user_connections_status ON user_connections(status);

ALTER TABLE user_connections ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own connections" ON user_connections;
CREATE POLICY "Users can view own connections" ON user_connections
  FOR SELECT USING (auth.uid() = requester_id OR auth.uid() = addressee_id);

DROP POLICY IF EXISTS "Users can create friend requests" ON user_connections;
CREATE POLICY "Users can create friend requests" ON user_connections
  FOR INSERT WITH CHECK (auth.uid() = requester_id);

DROP POLICY IF EXISTS "Addressee can update connection status" ON user_connections;
CREATE POLICY "Addressee can update connection status" ON user_connections
  FOR UPDATE USING (auth.uid() = addressee_id) WITH CHECK (auth.uid() = addressee_id);

DROP POLICY IF EXISTS "Users can delete own sent requests" ON user_connections;
CREATE POLICY "Users can delete own sent requests" ON user_connections
  FOR DELETE USING (auth.uid() = requester_id AND status = 'pending');

COMMENT ON TABLE user_connections IS 'Friend request management with status tracking';

-- Table 2: conversations (1-to-1 and group chats)
CREATE TABLE IF NOT EXISTS conversations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  participant_1_id UUID REFERENCES user_profiles(id) ON DELETE CASCADE,
  participant_2_id UUID REFERENCES user_profiles(id) ON DELETE CASCADE,
  is_group BOOLEAN NOT NULL DEFAULT FALSE,
  group_name TEXT CHECK (length(group_name) <= 100),
  created_by UUID REFERENCES user_profiles(id) ON DELETE SET NULL,
  current_key_version INTEGER NOT NULL DEFAULT 1,
  last_message_at TIMESTAMPTZ,
  archived_by_participant_1 BOOLEAN NOT NULL DEFAULT FALSE,
  archived_by_participant_2 BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT no_self_conversation CHECK (is_group = true OR participant_1_id != participant_2_id),
  CONSTRAINT canonical_ordering CHECK (is_group = true OR participant_1_id < participant_2_id),
  CONSTRAINT unique_conversation UNIQUE (participant_1_id, participant_2_id),
  CONSTRAINT check_group_participants CHECK (
    (is_group = false AND participant_1_id IS NOT NULL AND participant_2_id IS NOT NULL)
    OR
    (is_group = true AND participant_1_id IS NULL AND participant_2_id IS NULL AND created_by IS NOT NULL)
  )
);

CREATE INDEX IF NOT EXISTS idx_conversations_participant_1 ON conversations(participant_1_id);
CREATE INDEX IF NOT EXISTS idx_conversations_participant_2 ON conversations(participant_2_id);
CREATE INDEX IF NOT EXISTS idx_conversations_last_message ON conversations(last_message_at DESC);
CREATE INDEX IF NOT EXISTS idx_conversations_archived ON conversations(participant_1_id, archived_by_participant_1, participant_2_id, archived_by_participant_2);

ALTER TABLE conversations ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own conversations" ON conversations;
CREATE POLICY "Users can view own conversations" ON conversations
  FOR SELECT USING (auth.uid() = participant_1_id OR auth.uid() = participant_2_id);

DROP POLICY IF EXISTS "Users can create conversations with connections" ON conversations;
CREATE POLICY "Users can create conversations with connections" ON conversations
  FOR INSERT WITH CHECK (
    (auth.uid() = participant_1_id OR auth.uid() = participant_2_id) AND
    EXISTS (
      SELECT 1 FROM user_connections
      WHERE status = 'accepted' AND (
        (requester_id = participant_1_id AND addressee_id = participant_2_id) OR
        (requester_id = participant_2_id AND addressee_id = participant_1_id)
      )
    )
  );

-- Admin can create conversations with any user (Feature 002 - welcome messages)
-- Uses dynamic lookup by username to avoid hardcoded UUID dependency
DROP POLICY IF EXISTS "Admin can create any conversation" ON conversations;
CREATE POLICY "Admin can create any conversation" ON conversations
  FOR INSERT WITH CHECK (
    auth.uid() = (SELECT id FROM public.user_profiles WHERE username = 'spoketowork' LIMIT 1)
  );

-- Users can create conversations with admin for welcome messages (Feature 004)
-- This allows the client-side welcome service to create the conversation
-- Uses dynamic lookup by username to avoid hardcoded UUID dependency
DROP POLICY IF EXISTS "Users can create conversation with admin" ON conversations;
CREATE POLICY "Users can create conversation with admin" ON conversations
  FOR INSERT WITH CHECK (
    (auth.uid() = participant_1_id OR auth.uid() = participant_2_id) AND
    (participant_1_id = (SELECT id FROM public.user_profiles WHERE username = 'spoketowork' LIMIT 1) OR
     participant_2_id = (SELECT id FROM public.user_profiles WHERE username = 'spoketowork' LIMIT 1))
  );

DROP POLICY IF EXISTS "System can update last_message_at" ON conversations;
CREATE POLICY "System can update last_message_at" ON conversations
  FOR UPDATE TO service_role USING (true);

-- Allow users to archive/unarchive their own conversations
DROP POLICY IF EXISTS "Users can update own conversation archive status" ON conversations;
CREATE POLICY "Users can update own conversation archive status" ON conversations
  FOR UPDATE USING (auth.uid() = participant_1_id OR auth.uid() = participant_2_id)
  WITH CHECK (auth.uid() = participant_1_id OR auth.uid() = participant_2_id);

COMMENT ON TABLE conversations IS '1-to-1 and group conversations with canonical ordering';

-- Table 2b: conversation_members (for group chats)
-- Must be created before messages table so RLS policies can reference it
CREATE TABLE IF NOT EXISTS conversation_members (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id UUID NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES user_profiles(id) ON DELETE CASCADE,
  role TEXT NOT NULL DEFAULT 'member' CHECK (role IN ('owner', 'member')),
  joined_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  left_at TIMESTAMPTZ,
  key_version_joined INTEGER NOT NULL DEFAULT 1,
  key_status TEXT NOT NULL DEFAULT 'active' CHECK (key_status IN ('active', 'pending')),
  archived BOOLEAN NOT NULL DEFAULT FALSE,
  muted BOOLEAN NOT NULL DEFAULT FALSE
);

-- CHK025: Unique active membership per user per conversation
CREATE UNIQUE INDEX IF NOT EXISTS idx_unique_active_membership
  ON conversation_members(conversation_id, user_id) WHERE left_at IS NULL;

COMMENT ON TABLE conversation_members IS 'Group chat membership with roles and key versioning';

-- Table 3: messages (Encrypted content)
CREATE TABLE IF NOT EXISTS messages (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id UUID NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  sender_id UUID NOT NULL REFERENCES user_profiles(id) ON DELETE CASCADE,
  encrypted_content TEXT NOT NULL,
  initialization_vector TEXT NOT NULL,
  sequence_number BIGINT NOT NULL,
  deleted BOOLEAN NOT NULL DEFAULT false,
  edited BOOLEAN NOT NULL DEFAULT false,
  edited_at TIMESTAMPTZ,
  delivered_at TIMESTAMPTZ,
  read_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  -- Note: sender_is_participant validation enforced by RLS policy, not CHECK constraint
  -- (PostgreSQL doesn't allow subqueries in CHECK constraints)
  CONSTRAINT unique_sequence UNIQUE (conversation_id, sequence_number)
);

CREATE INDEX IF NOT EXISTS idx_messages_conversation ON messages(conversation_id, sequence_number DESC);
CREATE INDEX IF NOT EXISTS idx_messages_sender ON messages(sender_id);
CREATE INDEX IF NOT EXISTS idx_messages_created_at ON messages(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_messages_unread ON messages(read_at) WHERE read_at IS NULL;

ALTER TABLE messages ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view messages in own conversations" ON messages;
CREATE POLICY "Users can view messages in own conversations" ON messages
  FOR SELECT USING (
    -- Direct messages: check conversations table
    EXISTS (
      SELECT 1 FROM conversations c
      WHERE c.id = messages.conversation_id
        AND c.is_group = false
        AND (c.participant_1_id = auth.uid() OR c.participant_2_id = auth.uid())
    )
    -- Group messages: check conversation_members table
    OR EXISTS (
      SELECT 1 FROM conversation_members cm
      WHERE cm.conversation_id = messages.conversation_id
        AND cm.user_id = auth.uid()
        AND cm.left_at IS NULL
    )
  );

DROP POLICY IF EXISTS "Users can send messages to own conversations" ON messages;
CREATE POLICY "Users can send messages to own conversations" ON messages
  FOR INSERT WITH CHECK (
    sender_id = auth.uid() AND (
      -- Direct messages: check conversations table
      EXISTS (
        SELECT 1 FROM conversations c
        WHERE c.id = messages.conversation_id
          AND c.is_group = false
          AND (c.participant_1_id = auth.uid() OR c.participant_2_id = auth.uid())
      )
      -- Group messages: check conversation_members table
      OR EXISTS (
        SELECT 1 FROM conversation_members cm
        WHERE cm.conversation_id = messages.conversation_id
          AND cm.user_id = auth.uid()
          AND cm.left_at IS NULL
      )
    )
  );

-- Users can insert welcome messages from admin (Feature 004)
-- Allows client-side welcome service to insert message with sender_id = admin
-- Only allowed in conversations where user is a participant with admin
-- Uses dynamic lookup by username to avoid hardcoded UUID dependency
DROP POLICY IF EXISTS "Users can insert welcome message from admin" ON messages;
CREATE POLICY "Users can insert welcome message from admin" ON messages
  FOR INSERT WITH CHECK (
    sender_id = (SELECT id FROM public.user_profiles WHERE username = 'spoketowork' LIMIT 1) AND
    EXISTS (
      SELECT 1 FROM conversations
      WHERE conversations.id = conversation_id AND (
        (conversations.participant_1_id = auth.uid() AND
         conversations.participant_2_id = (SELECT id FROM public.user_profiles WHERE username = 'spoketowork' LIMIT 1)) OR
        (conversations.participant_2_id = auth.uid() AND
         conversations.participant_1_id = (SELECT id FROM public.user_profiles WHERE username = 'spoketowork' LIMIT 1))
      )
    )
  );

DROP POLICY IF EXISTS "Users can edit own messages" ON messages;
CREATE POLICY "Users can edit own messages" ON messages
  FOR UPDATE USING (sender_id = auth.uid())
  WITH CHECK (sender_id = auth.uid() AND created_at > now() - INTERVAL '15 minutes');

-- Allow recipients to mark messages as read (update read_at field)
-- This is separate from edit policy because recipients need to update messages they didn't send
DROP POLICY IF EXISTS "Recipients can mark messages as read" ON messages;
CREATE POLICY "Recipients can mark messages as read" ON messages
  FOR UPDATE USING (
    EXISTS (
      SELECT 1 FROM conversations
      WHERE conversations.id = messages.conversation_id AND (
        conversations.participant_1_id = auth.uid() OR
        conversations.participant_2_id = auth.uid()
      )
    )
    AND sender_id != auth.uid()
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM conversations
      WHERE conversations.id = messages.conversation_id AND (
        conversations.participant_1_id = auth.uid() OR
        conversations.participant_2_id = auth.uid()
      )
    )
    AND sender_id != auth.uid()
  );

DROP POLICY IF EXISTS "Users cannot delete messages" ON messages;
CREATE POLICY "Users cannot delete messages" ON messages
  FOR DELETE USING (false);

COMMENT ON TABLE messages IS 'E2E encrypted messages with 15-minute edit window';

-- Table 4: user_encryption_keys (Public ECDH keys + password-derived salt)
-- encryption_salt: Base64-encoded 16-byte Argon2 salt for password-derived keys
-- NULL salt indicates legacy random-generated keys requiring migration (Feature 032)
CREATE TABLE IF NOT EXISTS user_encryption_keys (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES user_profiles(id) ON DELETE CASCADE,
  public_key JSONB NOT NULL,
  encryption_salt TEXT, -- Base64 Argon2 salt (NULL = legacy keys)
  device_id TEXT,
  expires_at TIMESTAMPTZ,
  revoked BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT unique_user_device UNIQUE (user_id, device_id)
);

CREATE INDEX IF NOT EXISTS idx_user_encryption_keys_user ON user_encryption_keys(user_id);
CREATE INDEX IF NOT EXISTS idx_user_encryption_keys_active ON user_encryption_keys(user_id, revoked, expires_at)
  WHERE revoked = false;
CREATE INDEX IF NOT EXISTS idx_user_encryption_keys_salt ON user_encryption_keys(user_id)
  WHERE encryption_salt IS NOT NULL;

ALTER TABLE user_encryption_keys ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Anyone can view public keys" ON user_encryption_keys;
CREATE POLICY "Anyone can view public keys" ON user_encryption_keys
  FOR SELECT USING (true);

DROP POLICY IF EXISTS "Users can create own keys" ON user_encryption_keys;
CREATE POLICY "Users can create own keys" ON user_encryption_keys
  FOR INSERT WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "Users can revoke own keys" ON user_encryption_keys;
CREATE POLICY "Users can revoke own keys" ON user_encryption_keys
  FOR UPDATE USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "Users cannot delete keys" ON user_encryption_keys;
CREATE POLICY "Users cannot delete keys" ON user_encryption_keys
  FOR DELETE USING (false);

COMMENT ON TABLE user_encryption_keys IS 'Public ECDH keys - private keys NEVER in database';

-- Table 5: conversation_keys (Encrypted shared secrets)
CREATE TABLE IF NOT EXISTS conversation_keys (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id UUID NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  encrypted_shared_secret TEXT NOT NULL,
  key_version INTEGER NOT NULL DEFAULT 1,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT unique_conversation_user_version UNIQUE (conversation_id, user_id, key_version)
);

CREATE INDEX IF NOT EXISTS idx_conversation_keys_conversation ON conversation_keys(conversation_id);
CREATE INDEX IF NOT EXISTS idx_conversation_keys_user ON conversation_keys(user_id);

ALTER TABLE conversation_keys ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own conversation keys" ON conversation_keys;
CREATE POLICY "Users can view own conversation keys" ON conversation_keys
  FOR SELECT USING (user_id = auth.uid());

DROP POLICY IF EXISTS "Users can create conversation keys" ON conversation_keys;
CREATE POLICY "Users can create conversation keys" ON conversation_keys
  FOR INSERT WITH CHECK (
    user_id = auth.uid() AND
    EXISTS (
      SELECT 1 FROM conversations
      WHERE conversations.id = conversation_id AND (
        conversations.participant_1_id = auth.uid() OR
        conversations.participant_2_id = auth.uid()
      )
    )
  );

DROP POLICY IF EXISTS "Users cannot update keys" ON conversation_keys;
CREATE POLICY "Users cannot update keys" ON conversation_keys
  FOR UPDATE USING (false);

DROP POLICY IF EXISTS "Users cannot delete keys" ON conversation_keys;
CREATE POLICY "Users cannot delete keys" ON conversation_keys
  FOR DELETE USING (false);

COMMENT ON TABLE conversation_keys IS 'Immutable encrypted shared secrets';

-- Table 6: typing_indicators (Real-time typing status)
CREATE TABLE IF NOT EXISTS typing_indicators (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id UUID NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES user_profiles(id) ON DELETE CASCADE,
  is_typing BOOLEAN NOT NULL DEFAULT true,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT unique_conversation_user UNIQUE (conversation_id, user_id)
);

CREATE INDEX IF NOT EXISTS idx_typing_indicators_conversation ON typing_indicators(conversation_id, updated_at DESC);

ALTER TABLE typing_indicators ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view typing in own conversations" ON typing_indicators;
CREATE POLICY "Users can view typing in own conversations" ON typing_indicators
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM conversations
      WHERE conversations.id = typing_indicators.conversation_id AND (
        conversations.participant_1_id = auth.uid() OR
        conversations.participant_2_id = auth.uid()
      )
    )
  );

DROP POLICY IF EXISTS "Users can insert own typing status" ON typing_indicators;
CREATE POLICY "Users can insert own typing status" ON typing_indicators
  FOR INSERT WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "Users can update own typing status" ON typing_indicators;
CREATE POLICY "Users can update own typing status" ON typing_indicators
  FOR UPDATE USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "System can clean up old indicators" ON typing_indicators;
CREATE POLICY "System can clean up old indicators" ON typing_indicators
  FOR DELETE TO service_role USING (updated_at < now() - INTERVAL '5 seconds');

COMMENT ON TABLE typing_indicators IS 'Real-time typing with auto-expire after 5 seconds';

-- Messaging Triggers
CREATE OR REPLACE FUNCTION update_conversation_timestamp()
RETURNS TRIGGER SECURITY DEFINER SET search_path = public LANGUAGE plpgsql AS $$
BEGIN
  UPDATE conversations SET last_message_at = NEW.created_at WHERE id = NEW.conversation_id;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_message_inserted ON messages;
CREATE TRIGGER on_message_inserted
  AFTER INSERT ON messages
  FOR EACH ROW EXECUTE FUNCTION update_conversation_timestamp();

CREATE OR REPLACE FUNCTION assign_sequence_number()
RETURNS TRIGGER SECURITY DEFINER SET search_path = public LANGUAGE plpgsql AS $$
DECLARE next_seq BIGINT;
BEGIN
  SELECT COALESCE(MAX(sequence_number), 0) + 1 INTO next_seq
  FROM messages WHERE conversation_id = NEW.conversation_id;
  NEW.sequence_number := next_seq;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS before_message_insert ON messages;
CREATE TRIGGER before_message_insert
  BEFORE INSERT ON messages
  FOR EACH ROW EXECUTE FUNCTION assign_sequence_number();

COMMENT ON FUNCTION update_conversation_timestamp() IS 'Auto-update conversation.last_message_at';
COMMENT ON FUNCTION assign_sequence_number() IS 'Auto-increment message sequence numbers';

-- Grant permissions for messaging tables
GRANT ALL ON user_connections TO authenticated, service_role;
GRANT ALL ON conversations TO authenticated, service_role;
GRANT ALL ON messages TO authenticated, service_role;
-- user_encryption_keys: everyone may read PUBLIC keys, nobody may read SALTS.
--
-- "Anyone can view public keys" is USING (true), because peers genuinely need
-- each other's public keys to derive a shared secret. But RLS is row-level, so
-- that policy also exposed `encryption_salt` — and key-derivation.ts states:
-- "Same password + salt always produces the same ECDH P-256 key pair"
-- (password + salt -> Argon2id -> seed -> private key -> public key).
--
-- Salt plus public key is therefore an OFFLINE PASSWORD ORACLE: derive a
-- keypair from each guessed password and compare the result to the stored
-- public key. A hit yields both the password and the private key that decrypts
-- that user's messages. Argon2id makes each guess expensive, which is a real
-- mitigation, but this turns a rate-limited online attack into an unbounded
-- offline one.
--
-- Column-scoped SELECT removes the salt from every client read path. The owner
-- still needs their own salt to re-derive keys on another device; that goes
-- through get_own_encryption_salt() below. INSERT keeps full column access —
-- writing your own salt is fine, reading someone else's is not.
-- NOTE the `anon` in this REVOKE. Supabase's default privileges grant ALL to
-- BOTH anon and authenticated on every table in this schema, so revoking from
-- `authenticated` alone leaves the anon role holding the exact privilege you
-- just removed. Messaging requires a session, so anon gets nothing here.
REVOKE ALL ON user_encryption_keys FROM anon, authenticated;
GRANT SELECT (id, user_id, public_key, device_id, expires_at, revoked, created_at)
  ON user_encryption_keys TO authenticated;
GRANT INSERT, UPDATE, DELETE ON user_encryption_keys TO authenticated;
GRANT ALL ON user_encryption_keys TO service_role;

CREATE OR REPLACE FUNCTION get_own_encryption_salt()
RETURNS TEXT
SECURITY DEFINER
SET search_path = public
LANGUAGE sql
STABLE
AS $$
  SELECT encryption_salt
  FROM user_encryption_keys
  WHERE user_id = auth.uid() AND revoked = false
  ORDER BY created_at DESC
  LIMIT 1;
$$;

REVOKE ALL ON FUNCTION get_own_encryption_salt() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION get_own_encryption_salt() TO authenticated;

COMMENT ON FUNCTION get_own_encryption_salt() IS
  'Returns the callers own encryption salt. The salt column is not SELECTable by clients because salt+public_key is an offline password oracle.';
GRANT ALL ON conversation_keys TO authenticated, service_role;
GRANT ALL ON typing_indicators TO authenticated, service_role;

-- ============================================================================
-- PART 10.5: GROUP CHAT SUPPORT (Feature 010)
-- ============================================================================
-- Symmetric key encryption for group messages
-- Features: Up to 200 members, key versioning, history restriction, key rotation
-- Tables modified: conversations, messages
-- Tables new: conversation_members, group_keys

-- T006: Group columns already added in initial CREATE TABLE
-- (is_group, group_name, created_by, current_key_version)
-- Participant columns are already nullable from initial table definition
-- check_group_participants constraint already exists from initial table definition

-- T007: Add key_version column to messages table
ALTER TABLE messages
  ADD COLUMN IF NOT EXISTS key_version INTEGER NOT NULL DEFAULT 1;

-- T008: Add system message columns to messages table
ALTER TABLE messages
  ADD COLUMN IF NOT EXISTS is_system_message BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS system_message_type TEXT;

-- CHK027: Validate system_message_type enum values
ALTER TABLE messages DROP CONSTRAINT IF EXISTS check_system_message_type;
ALTER TABLE messages ADD CONSTRAINT check_system_message_type CHECK (
  system_message_type IS NULL
  OR system_message_type IN (
    'member_joined',
    'member_left',
    'member_removed',
    'group_created',
    'group_renamed',
    'ownership_transferred'
  )
);

-- T009: conversation_members table already created earlier (after conversations table)

-- T010: Create group_keys table
CREATE TABLE IF NOT EXISTS group_keys (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id UUID NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES user_profiles(id) ON DELETE CASCADE,
  key_version INTEGER NOT NULL DEFAULT 1,
  encrypted_key TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_by UUID NOT NULL REFERENCES user_profiles(id),
  CONSTRAINT unique_group_key_version UNIQUE (conversation_id, user_id, key_version)
);

-- T011: Add indexes for conversation_members and group_keys tables
-- CHK026: Indexes for fast member list lookup
CREATE INDEX IF NOT EXISTS idx_conversation_members_conversation
  ON conversation_members(conversation_id) WHERE left_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_conversation_members_user
  ON conversation_members(user_id) WHERE left_at IS NULL;

-- Indexes for group_keys
CREATE INDEX IF NOT EXISTS idx_group_keys_conversation
  ON group_keys(conversation_id, key_version DESC);
CREATE INDEX IF NOT EXISTS idx_group_keys_user
  ON group_keys(user_id, conversation_id);

-- T012: Enable RLS on conversation_members and group_keys tables
ALTER TABLE conversation_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE group_keys ENABLE ROW LEVEL SECURITY;

-- T013: RLS policies for conversation_members
-- NOTE: These policies query 'conversations' table instead of self-referencing
-- to avoid infinite recursion during policy evaluation

-- SELECT: Members can see other members of their conversations
DROP POLICY IF EXISTS "Members can view conversation members" ON conversation_members;
CREATE POLICY "Members can view conversation members" ON conversation_members
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM conversations c
      WHERE c.id = conversation_members.conversation_id
        AND (c.participant_1_id = auth.uid() OR c.participant_2_id = auth.uid())
    )
  );

-- INSERT: Any member can add (connection validation in service layer)
DROP POLICY IF EXISTS "Members can add to their conversations" ON conversation_members;
CREATE POLICY "Members can add to their conversations" ON conversation_members
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM conversations c
      WHERE c.id = conversation_members.conversation_id
        AND (c.participant_1_id = auth.uid() OR c.participant_2_id = auth.uid())
    )
    OR user_id = auth.uid()  -- Self-join on creation
  );

-- UPDATE: Members can update own preferences, owners can update others
DROP POLICY IF EXISTS "Members can update membership" ON conversation_members;
CREATE POLICY "Members can update membership" ON conversation_members
  FOR UPDATE USING (
    user_id = auth.uid()
    OR EXISTS (
      SELECT 1 FROM conversations c
      WHERE c.id = conversation_members.conversation_id
        AND (c.participant_1_id = auth.uid() OR c.participant_2_id = auth.uid())
    )
  );

-- DELETE: No direct deletes - use soft delete via left_at
DROP POLICY IF EXISTS "No direct member deletes" ON conversation_members;
CREATE POLICY "No direct member deletes" ON conversation_members
  FOR DELETE USING (false);

-- T014: RLS policies for group_keys

-- SELECT: Users can only see their own encrypted keys (and must be active member)
DROP POLICY IF EXISTS "Users can view their own keys" ON group_keys;
CREATE POLICY "Users can view their own keys" ON group_keys
  FOR SELECT USING (
    user_id = auth.uid()
    AND EXISTS (
      SELECT 1 FROM conversation_members cm
      WHERE cm.conversation_id = group_keys.conversation_id
        AND cm.user_id = auth.uid()
        AND cm.left_at IS NULL
    )
  );

-- INSERT: Active members can distribute keys
DROP POLICY IF EXISTS "Members can distribute keys" ON group_keys;
CREATE POLICY "Members can distribute keys" ON group_keys
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM conversation_members cm
      WHERE cm.conversation_id = conversation_id
        AND cm.user_id = auth.uid()
        AND cm.left_at IS NULL
    )
  );

-- UPDATE: No updates allowed - keys are immutable
DROP POLICY IF EXISTS "Keys are immutable" ON group_keys;
CREATE POLICY "Keys are immutable" ON group_keys
  FOR UPDATE USING (false);

-- DELETE: No direct deletes - orphaned keys are harmless
DROP POLICY IF EXISTS "No direct key deletes" ON group_keys;
CREATE POLICY "No direct key deletes" ON group_keys
  FOR DELETE USING (false);

-- T014a: Update messages table RLS for group membership

-- Drop and recreate SELECT policy to support both 1-to-1 and groups
DROP POLICY IF EXISTS "Users can view messages in own conversations" ON messages;
CREATE POLICY "Users can view messages in own conversations" ON messages
  FOR SELECT USING (
    -- 1-to-1 conversations: check participant columns
    EXISTS (
      SELECT 1 FROM conversations c
      WHERE c.id = messages.conversation_id
        AND c.is_group = false
        AND (c.participant_1_id = auth.uid() OR c.participant_2_id = auth.uid())
    )
    OR
    -- Group conversations: check membership via junction table
    EXISTS (
      SELECT 1 FROM conversation_members cm
      WHERE cm.conversation_id = messages.conversation_id
        AND cm.user_id = auth.uid()
        AND cm.left_at IS NULL
    )
  );

-- Drop and recreate INSERT policy to support both 1-to-1 and groups
DROP POLICY IF EXISTS "Users can send messages to own conversations" ON messages;
CREATE POLICY "Users can send messages to own conversations" ON messages
  FOR INSERT WITH CHECK (
    sender_id = auth.uid()
    AND (
      -- 1-to-1: existing logic
      EXISTS (
        SELECT 1 FROM conversations c
        WHERE c.id = conversation_id
          AND c.is_group = false
          AND (c.participant_1_id = auth.uid() OR c.participant_2_id = auth.uid())
      )
      OR
      -- Group: check active membership
      EXISTS (
        SELECT 1 FROM conversation_members cm
        WHERE cm.conversation_id = conversation_id
          AND cm.user_id = auth.uid()
          AND cm.left_at IS NULL
      )
    )
  );

-- Grant permissions for new tables
GRANT ALL ON conversation_members TO authenticated, service_role;
GRANT ALL ON group_keys TO authenticated, service_role;

-- Enable realtime for group tables
ALTER TABLE conversation_members REPLICA IDENTITY FULL;
ALTER TABLE group_keys REPLICA IDENTITY FULL;

COMMENT ON TABLE conversation_members IS 'Junction table linking users to group conversations with membership metadata';
COMMENT ON TABLE group_keys IS 'Encrypted symmetric group keys per member per version';

-- ============================================================================
-- MIGRATION COMPLETE
-- ============================================================================
-- Created:
--   ✅ Payment tables: payment_intents, payment_results, subscriptions, webhook_events, payment_provider_config
--   ✅ Auth tables: user_profiles, auth_audit_logs
--   ✅ Security tables: rate_limit_attempts
--   ✅ Messaging tables: user_connections, conversations, messages, user_encryption_keys, conversation_keys, typing_indicators
--   ✅ Group chat tables: conversation_members, group_keys (Feature 010)
--   ✅ Storage buckets: avatars (5MB limit, public read)
--   ✅ Functions: update_updated_at_column, create_user_profile, cleanup_old_audit_logs, check_rate_limit, record_failed_attempt, update_conversation_timestamp, assign_sequence_number
--   ✅ Triggers: on_auth_user_created, update_user_profiles_updated_at, on_message_inserted, before_message_insert
--   ✅ RLS policies: All tables + storage.objects protected with auth.uid() (35 total policies)
--   ✅ Avatar policies: 4 policies (user isolation + public read)
--   ✅ Messaging policies: 17 policies (E2E encryption, user isolation, 15-min edit window)
--   ✅ Group chat policies: 8 policies (membership access, key distribution)
--   ✅ Permissions: Authenticated users + service role (all tables)
--   ✅ Test user: test@example.com (primary, email confirmed)
--   ✅ Admin user: spoketowork (Feature 002 - welcome messages)
-- ============================================================================

-- Admin profile for system welcome messages (Feature 002)
-- Fixed UUID: 00000000-0000-0000-0000-000000000001 (matches seed-test-users.ts)
-- Only insert if admin user exists in auth.users (created via Supabase Auth)
INSERT INTO user_profiles (id, username, display_name, welcome_message_sent)
SELECT '00000000-0000-0000-0000-000000000001', 'spoketowork', 'SpokeToWork', TRUE
WHERE EXISTS (SELECT 1 FROM auth.users WHERE id = '00000000-0000-0000-0000-000000000001')
ON CONFLICT (id) DO NOTHING;

-- ============================================================================
-- Feature 004: Populate OAuth user profiles (one-time migration)
-- Only updates NULL display_name for OAuth users
-- Idempotent: Safe to run multiple times (FR-006)
-- ============================================================================
UPDATE public.user_profiles p
SET
  display_name = COALESCE(
    u.raw_user_meta_data->>'full_name',
    u.raw_user_meta_data->>'name',
    split_part(u.email, '@', 1),
    'Anonymous User'
  ),
  avatar_url = COALESCE(p.avatar_url, u.raw_user_meta_data->>'avatar_url')
FROM auth.users u
WHERE p.id = u.id
  AND p.display_name IS NULL
  AND u.raw_app_meta_data->>'provider' IS DISTINCT FROM 'email';

-- ============================================================================
-- PART 10: REALTIME CONFIGURATION
-- Enable realtime subscriptions for messaging tables
-- ============================================================================

-- Set replica identity to FULL for realtime updates
-- This allows Supabase Realtime to track changes to these tables
ALTER TABLE conversations REPLICA IDENTITY FULL;
ALTER TABLE messages REPLICA IDENTITY FULL;

-- Note: The supabase_realtime publication is managed by Supabase.
-- To enable realtime for these tables, run this in the Supabase SQL Editor
-- (outside of transaction, as publication changes require it):
--
-- ALTER PUBLICATION supabase_realtime ADD TABLE conversations;
-- ALTER PUBLICATION supabase_realtime ADD TABLE messages;
--
-- Or enable via Supabase Dashboard: Database > Replication

-- ============================================================================
-- PART 11: COMPANY MANAGEMENT (Feature 011)
-- ============================================================================
-- Job seeker company tracking with offline support
-- Features: CRUD, geocoding, status tracking, import/export
-- ============================================================================

-- Companies table for job seeker tracking
CREATE TABLE IF NOT EXISTS companies (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,

  -- Company identity
  name TEXT NOT NULL CHECK (length(name) >= 1 AND length(name) <= 200),

  -- Contact information
  contact_name TEXT CHECK (length(contact_name) <= 100),
  contact_title TEXT CHECK (length(contact_title) <= 100),
  phone TEXT CHECK (length(phone) <= 30),
  email TEXT CHECK (length(email) <= 254),
  website TEXT CHECK (length(website) <= 500),
  careers_url TEXT CHECK (length(careers_url) <= 500),

  -- Location
  address TEXT NOT NULL CHECK (length(address) >= 1 AND length(address) <= 500),
  latitude DECIMAL(10, 8) NOT NULL CHECK (latitude >= -90 AND latitude <= 90),
  longitude DECIMAL(11, 8) NOT NULL CHECK (longitude >= -180 AND longitude <= 180),
  extended_range BOOLEAN NOT NULL DEFAULT FALSE,

  -- Tracking
  status TEXT NOT NULL DEFAULT 'not_contacted' CHECK (status IN (
    'not_contacted', 'contacted', 'follow_up', 'meeting', 'outcome_positive', 'outcome_negative'
  )),
  priority INTEGER NOT NULL DEFAULT 3 CHECK (priority >= 1 AND priority <= 5),
  notes TEXT CHECK (length(notes) <= 5000),
  follow_up_date DATE,

  -- Route assignment (nullable, references future route feature)
  route_id UUID,

  -- State
  is_active BOOLEAN NOT NULL DEFAULT TRUE,

  -- Timestamps
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  -- Uniqueness constraint: name + address per user
  CONSTRAINT unique_company_per_user UNIQUE (user_id, name, address)
);

-- Indexes for common queries
CREATE INDEX IF NOT EXISTS idx_companies_user_id ON companies(user_id);
CREATE INDEX IF NOT EXISTS idx_companies_status ON companies(user_id, status);
CREATE INDEX IF NOT EXISTS idx_companies_priority ON companies(user_id, priority DESC);
CREATE INDEX IF NOT EXISTS idx_companies_follow_up ON companies(user_id, follow_up_date) WHERE follow_up_date IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_companies_active ON companies(user_id, is_active);
CREATE INDEX IF NOT EXISTS idx_companies_route ON companies(route_id) WHERE route_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_companies_name_search ON companies USING gin(to_tsvector('english', name));

-- Enable RLS
ALTER TABLE companies ENABLE ROW LEVEL SECURITY;

-- RLS Policies: User isolation
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'companies' AND policyname = 'Users can view own companies') THEN
DROP POLICY IF EXISTS "Users can view own companies" ON companies;
    CREATE POLICY "Users can view own companies" ON companies
      FOR SELECT USING (auth.uid() = user_id);
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'companies' AND policyname = 'Users can create own companies') THEN
DROP POLICY IF EXISTS "Users can create own companies" ON companies;
    CREATE POLICY "Users can create own companies" ON companies
      FOR INSERT WITH CHECK (auth.uid() = user_id);
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'companies' AND policyname = 'Users can update own companies') THEN
DROP POLICY IF EXISTS "Users can update own companies" ON companies;
    CREATE POLICY "Users can update own companies" ON companies
      FOR UPDATE USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'companies' AND policyname = 'Users can delete own companies') THEN
DROP POLICY IF EXISTS "Users can delete own companies" ON companies;
    CREATE POLICY "Users can delete own companies" ON companies
      FOR DELETE USING (auth.uid() = user_id);
  END IF;
END $$;

-- Auto-update timestamp trigger (reuse existing function)
DROP TRIGGER IF EXISTS update_companies_updated_at ON companies;
CREATE TRIGGER update_companies_updated_at
  BEFORE UPDATE ON companies
  FOR EACH ROW
  EXECUTE FUNCTION update_updated_at_column();

-- Grant permissions
GRANT ALL ON companies TO authenticated;
GRANT ALL ON companies TO service_role;

COMMENT ON TABLE companies IS 'Job seeker company tracking for route planning (Feature 011)';

-- Home location lives in its OWN table, deliberately not on user_profiles.
--
-- user_profiles carries a "search profiles" SELECT policy of USING (true) so
-- friend search and worker discovery can find other people. RLS is row-level
-- and CANNOT restrict columns, so every column on that table is readable by
-- every authenticated user. Home address and exact coordinates must therefore
-- not live there — a residential address is the most sensitive field this
-- product holds, and this is a bicycle-commute app whose users are job seekers.
--
-- Splitting the table is what makes the restriction enforceable, rather than
-- relying on every caller remembering to pass an explicit column list.
CREATE TABLE IF NOT EXISTS user_home_locations (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  home_address TEXT CHECK (length(home_address) <= 500),
  home_latitude DECIMAL(10, 8) CHECK (home_latitude >= -90 AND home_latitude <= 90),
  home_longitude DECIMAL(11, 8) CHECK (home_longitude >= -180 AND home_longitude <= 180),
  distance_radius_miles INTEGER DEFAULT 20 CHECK (distance_radius_miles >= 1 AND distance_radius_miles <= 100),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE user_home_locations ENABLE ROW LEVEL SECURITY;

-- Own row only. There is no cross-user read path, by design.
DROP POLICY IF EXISTS "Users view own home location" ON user_home_locations;
CREATE POLICY "Users view own home location" ON user_home_locations
  FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users insert own home location" ON user_home_locations;
CREATE POLICY "Users insert own home location" ON user_home_locations
  FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users update own home location" ON user_home_locations;
CREATE POLICY "Users update own home location" ON user_home_locations
  FOR UPDATE TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users delete own home location" ON user_home_locations;
CREATE POLICY "Users delete own home location" ON user_home_locations
  FOR DELETE TO authenticated USING (auth.uid() = user_id);

GRANT SELECT, INSERT, UPDATE, DELETE ON user_home_locations TO authenticated;
GRANT ALL ON user_home_locations TO service_role;

DROP TRIGGER IF EXISTS update_user_home_locations_updated_at ON user_home_locations;
CREATE TRIGGER update_user_home_locations_updated_at
  BEFORE UPDATE ON user_home_locations
  FOR EACH ROW
  EXECUTE FUNCTION update_updated_at_column();

COMMENT ON TABLE user_home_locations IS
  'Private home location, one row per user. Separate from user_profiles because that table is world-readable to authenticated users and RLS cannot restrict columns.';
-- Note: metro_area_id column is added to user_profiles later, after metro_areas exists

-- ============================================================================
-- PART 11b: JOB APPLICATIONS (Feature 011 Evolution)
-- ============================================================================
-- Multiple job applications per company for job hunt tracking
-- ============================================================================

-- Job applications table - child of companies
CREATE TABLE IF NOT EXISTS job_applications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id UUID NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,

  -- Position details
  position_title TEXT CHECK (length(position_title) <= 200),
  job_link TEXT CHECK (length(job_link) <= 1000),
  position_url TEXT CHECK (length(position_url) <= 1000),
  status_url TEXT CHECK (length(status_url) <= 1000),
  work_location_type TEXT NOT NULL DEFAULT 'on_site' CHECK (work_location_type IN (
    'remote', 'hybrid', 'on_site'
  )),

  -- Application tracking
  status TEXT NOT NULL DEFAULT 'not_applied' CHECK (status IN (
    'not_applied', 'applied', 'screening', 'interviewing', 'offer', 'closed'
  )),
  outcome TEXT NOT NULL DEFAULT 'pending' CHECK (outcome IN (
    'pending', 'hired', 'rejected', 'withdrawn', 'ghosted', 'offer_declined'
  )),
  date_applied DATE,
  interview_date TIMESTAMPTZ,

  -- Tracking (moved from company level)
  priority INTEGER NOT NULL DEFAULT 3 CHECK (priority >= 1 AND priority <= 5),
  notes TEXT CHECK (length(notes) <= 5000),
  follow_up_date DATE,

  -- State
  is_active BOOLEAN NOT NULL DEFAULT TRUE,

  -- Timestamps
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Indexes for common queries
-- company_id index: only create if column still exists (Feature 014 drops it later)
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns
             WHERE table_name = 'job_applications' AND column_name = 'company_id') THEN
    CREATE INDEX IF NOT EXISTS idx_job_applications_company ON job_applications(company_id);
  END IF;
END $$;
CREATE INDEX IF NOT EXISTS idx_job_applications_user ON job_applications(user_id);
CREATE INDEX IF NOT EXISTS idx_job_applications_status ON job_applications(user_id, status);
CREATE INDEX IF NOT EXISTS idx_job_applications_outcome ON job_applications(user_id, outcome);
CREATE INDEX IF NOT EXISTS idx_job_applications_date_applied ON job_applications(user_id, date_applied DESC);
CREATE INDEX IF NOT EXISTS idx_job_applications_follow_up ON job_applications(user_id, follow_up_date)
  WHERE follow_up_date IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_job_applications_active ON job_applications(user_id, is_active);

-- Enable RLS
ALTER TABLE job_applications ENABLE ROW LEVEL SECURITY;

-- RLS Policies: User isolation
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'job_applications'
                 AND policyname = 'Users can view own applications') THEN
DROP POLICY IF EXISTS "Users can view own applications" ON job_applications;
    CREATE POLICY "Users can view own applications" ON job_applications
      FOR SELECT USING (auth.uid() = user_id);
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'job_applications'
                 AND policyname = 'Users can create own applications') THEN
DROP POLICY IF EXISTS "Users can create own applications" ON job_applications;
    CREATE POLICY "Users can create own applications" ON job_applications
      FOR INSERT WITH CHECK (auth.uid() = user_id);
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'job_applications'
                 AND policyname = 'Users can update own applications') THEN
DROP POLICY IF EXISTS "Users can update own applications" ON job_applications;
    CREATE POLICY "Users can update own applications" ON job_applications
      FOR UPDATE USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'job_applications'
                 AND policyname = 'Users can delete own applications') THEN
DROP POLICY IF EXISTS "Users can delete own applications" ON job_applications;
    CREATE POLICY "Users can delete own applications" ON job_applications
      FOR DELETE USING (auth.uid() = user_id);
  END IF;
END $$;

-- Auto-update timestamp trigger
DROP TRIGGER IF EXISTS update_job_applications_updated_at ON job_applications;
CREATE TRIGGER update_job_applications_updated_at
  BEFORE UPDATE ON job_applications
  FOR EACH ROW
  EXECUTE FUNCTION update_updated_at_column();

-- Grant permissions
-- Owner-only table. RLS confines `authenticated` to their own rows, and the
-- only holders of these privileges are job seekers acting on their own tracker.
-- Employers do NOT reach this table — they use the employer_applications view
-- and employer_update_application_status() (see Feature 063). GRANT ALL also
-- carried TRUNCATE/REFERENCES/TRIGGER, which no client ever needs.
REVOKE ALL ON job_applications FROM authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON job_applications TO authenticated;
GRANT ALL ON job_applications TO service_role;

COMMENT ON TABLE job_applications IS 'Job applications tracking - multiple per company (Feature 011b)';

-- ============================================================================
-- DATA MIGRATION: Create one application per existing company
-- ============================================================================
-- Maps existing company status to new application status/outcome

-- Data migration: only runs if company_id column still exists (Feature 014 drops it later)
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns
             WHERE table_name = 'job_applications' AND column_name = 'company_id') THEN
    INSERT INTO job_applications (
      company_id, user_id, position_title, status, outcome,
      priority, notes, follow_up_date, is_active, created_at, updated_at
    )
    SELECT
      c.id, c.user_id, 'Imported Application',
      CASE c.status
        WHEN 'not_contacted' THEN 'not_applied'
        WHEN 'contacted' THEN 'applied'
        WHEN 'follow_up' THEN 'applied'
        WHEN 'meeting' THEN 'interviewing'
        WHEN 'outcome_positive' THEN 'closed'
        WHEN 'outcome_negative' THEN 'closed'
        ELSE 'not_applied'
      END,
      CASE c.status
        WHEN 'outcome_positive' THEN 'hired'
        WHEN 'outcome_negative' THEN 'rejected'
        ELSE 'pending'
      END,
      c.priority, c.notes, c.follow_up_date, c.is_active, c.created_at, c.updated_at
    FROM companies c
    WHERE NOT EXISTS (
      SELECT 1 FROM job_applications ja WHERE ja.company_id = c.id
    );
  END IF;
END $$;

-- ============================================================================
-- PART 12: MULTI-TENANT COMPANY DATA MODEL (Feature 012)
-- ============================================================================
-- Transform from single-user to multi-tenant with:
--   - Shared company registry (deduplicated, admin-managed)
--   - User-specific tracking records
--   - Metro area organization with PostGIS
--   - Moderated community contributions
-- ============================================================================

-- T001: Enable PostGIS extension for spatial queries
CREATE EXTENSION IF NOT EXISTS postgis;

-- T002: Enable pg_trgm extension for fuzzy name matching
CREATE EXTENSION IF NOT EXISTS pg_trgm;

-- T003: Add is_admin column to user_profiles for admin identification
ALTER TABLE user_profiles
  ADD COLUMN IF NOT EXISTS is_admin BOOLEAN NOT NULL DEFAULT FALSE;

COMMENT ON COLUMN user_profiles.is_admin IS 'Admin flag for moderation queue access (Feature 012)';

-- T004: Create company_status enum (if not exists via DO block)
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname = 'company_status') THEN
    CREATE TYPE company_status AS ENUM (
      'not_contacted',
      'contacted',
      'follow_up',
      'meeting',
      'applied',
      'interviewing',
      'offer',
      'closed'
    );
  END IF;
END $$;

-- T005: Create contribution_status enum
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname = 'contribution_status') THEN
    CREATE TYPE contribution_status AS ENUM (
      'pending',
      'approved',
      'rejected',
      'merged'
    );
  END IF;
END $$;

-- ============================================================================
-- PHASE 2: FOUNDATIONAL DATABASE SCHEMA (7 Tables)
-- ============================================================================

-- T014: Create metro_areas table
CREATE TABLE IF NOT EXISTS metro_areas (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name VARCHAR(100) NOT NULL,
  state VARCHAR(2) NOT NULL,
  center_lat DECIMAL(10, 7) NOT NULL,
  center_lng DECIMAL(10, 7) NOT NULL,
  radius_miles INTEGER NOT NULL DEFAULT 30,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT unique_metro_area UNIQUE (name, state)
);

CREATE INDEX IF NOT EXISTS idx_metro_areas_state ON metro_areas(state);

ALTER TABLE metro_areas ENABLE ROW LEVEL SECURITY;

-- Metro areas are public read
DROP POLICY IF EXISTS "Anyone can view metro areas" ON metro_areas;
CREATE POLICY "Anyone can view metro areas" ON metro_areas
  FOR SELECT USING (true);

COMMENT ON TABLE metro_areas IS 'Geographic regions organizing company data (Feature 012)';

-- Add metro_area_id to user_profiles now that metro_areas table exists
ALTER TABLE user_profiles
  ADD COLUMN IF NOT EXISTS metro_area_id UUID REFERENCES metro_areas(id);
COMMENT ON COLUMN user_profiles.metro_area_id IS 'Auto-assigned metro area based on home coordinates (Feature 012)';

-- T015: Create shared_companies table
CREATE TABLE IF NOT EXISTS shared_companies (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  metro_area_id UUID REFERENCES metro_areas(id),
  name VARCHAR(255) NOT NULL,
  website VARCHAR(500),
  careers_url VARCHAR(500),
  is_verified BOOLEAN NOT NULL DEFAULT FALSE,
  is_seed BOOLEAN NOT NULL DEFAULT FALSE, -- T087: Whether this company is seed data for new users
  default_priority INTEGER NOT NULL DEFAULT 3 CHECK (default_priority IN (1, 2, 3, 5)), -- T014: Default priority for new user seeding
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT unique_shared_company_per_metro UNIQUE (metro_area_id, name)
);

-- Add is_seed column if table existed without it (from partial migration)
DO $$
BEGIN
    ALTER TABLE shared_companies ADD COLUMN is_seed BOOLEAN NOT NULL DEFAULT FALSE;
EXCEPTION WHEN duplicate_column THEN NULL;
END $$;

-- Add default_priority column if table existed without it (Feature 014)
DO $$
BEGIN
    ALTER TABLE shared_companies ADD COLUMN default_priority INTEGER NOT NULL DEFAULT 3;
    ALTER TABLE shared_companies ADD CONSTRAINT check_default_priority CHECK (default_priority IN (1, 2, 3, 5));
EXCEPTION WHEN duplicate_column THEN NULL;
END $$;

-- GIN index for fuzzy name matching with pg_trgm
CREATE INDEX IF NOT EXISTS idx_shared_companies_name_trgm ON shared_companies USING gin(name gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_shared_companies_metro ON shared_companies(metro_area_id);
-- T091: Index for seed company queries
CREATE INDEX IF NOT EXISTS idx_shared_companies_seed ON shared_companies(metro_area_id, is_seed) WHERE is_seed = TRUE;

ALTER TABLE shared_companies ENABLE ROW LEVEL SECURITY;

-- Public read, admin write
DROP POLICY IF EXISTS "Anyone can view shared companies" ON shared_companies;
CREATE POLICY "Anyone can view shared companies" ON shared_companies
  FOR SELECT USING (true);

DROP POLICY IF EXISTS "Admin can insert shared companies" ON shared_companies;
CREATE POLICY "Admin can insert shared companies" ON shared_companies
  FOR INSERT WITH CHECK (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Admin can update shared companies" ON shared_companies;
CREATE POLICY "Admin can update shared companies" ON shared_companies
  FOR UPDATE USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Admin can delete shared companies" ON shared_companies;
CREATE POLICY "Admin can delete shared companies" ON shared_companies
  FOR DELETE USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

COMMENT ON TABLE shared_companies IS 'Deduplicated company registry, admin-managed (Feature 012)';

-- T016: Create company_locations table
CREATE TABLE IF NOT EXISTS company_locations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  shared_company_id UUID NOT NULL REFERENCES shared_companies(id) ON DELETE CASCADE,
  address VARCHAR(500) NOT NULL,
  latitude DECIMAL(10, 7) NOT NULL,
  longitude DECIMAL(10, 7) NOT NULL,
  phone VARCHAR(20),
  email VARCHAR(255),
  contact_name TEXT,
  contact_title TEXT,
  is_headquarters BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- GIST index for PostGIS spatial queries
CREATE INDEX IF NOT EXISTS idx_company_locations_geo ON company_locations
  USING GIST (CAST(ST_SetSRID(ST_Point(longitude, latitude), 4326) AS geography));
CREATE INDEX IF NOT EXISTS idx_company_locations_company ON company_locations(shared_company_id);

ALTER TABLE company_locations ENABLE ROW LEVEL SECURITY;

-- Public read, admin write
DROP POLICY IF EXISTS "Anyone can view company locations" ON company_locations;
CREATE POLICY "Anyone can view company locations" ON company_locations
  FOR SELECT USING (true);

DROP POLICY IF EXISTS "Admin can insert company locations" ON company_locations;
CREATE POLICY "Admin can insert company locations" ON company_locations
  FOR INSERT WITH CHECK (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Admin can update company locations" ON company_locations;
CREATE POLICY "Admin can update company locations" ON company_locations
  FOR UPDATE USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Admin can delete company locations" ON company_locations;
CREATE POLICY "Admin can delete company locations" ON company_locations
  FOR DELETE USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

COMMENT ON TABLE company_locations IS 'Physical addresses for shared companies (Feature 012)';

-- T017: Create user_company_tracking table
CREATE TABLE IF NOT EXISTS user_company_tracking (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  shared_company_id UUID NOT NULL REFERENCES shared_companies(id) ON DELETE CASCADE,
  location_id UUID REFERENCES company_locations(id),
  status company_status NOT NULL DEFAULT 'not_contacted',
  priority INTEGER NOT NULL DEFAULT 3 CHECK (priority >= 1 AND priority <= 5),
  notes TEXT,
  contact_name VARCHAR(100),
  contact_title VARCHAR(100),
  follow_up_date DATE,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT unique_user_company_location UNIQUE (user_id, shared_company_id, location_id)
);

CREATE INDEX IF NOT EXISTS idx_user_tracking_user ON user_company_tracking(user_id);
CREATE INDEX IF NOT EXISTS idx_user_tracking_company ON user_company_tracking(shared_company_id);
CREATE INDEX IF NOT EXISTS idx_user_tracking_status ON user_company_tracking(user_id, status);

ALTER TABLE user_company_tracking ENABLE ROW LEVEL SECURITY;

-- Users can only access their own tracking records
DROP POLICY IF EXISTS "Users can view own tracking" ON user_company_tracking;
CREATE POLICY "Users can view own tracking" ON user_company_tracking
  FOR SELECT USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admin can view all tracking" ON user_company_tracking;
CREATE POLICY "Admin can view all tracking" ON user_company_tracking
  FOR SELECT USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Users can create own tracking" ON user_company_tracking;
CREATE POLICY "Users can create own tracking" ON user_company_tracking
  FOR INSERT WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update own tracking" ON user_company_tracking;
CREATE POLICY "Users can update own tracking" ON user_company_tracking
  FOR UPDATE USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can delete own tracking" ON user_company_tracking;
CREATE POLICY "Users can delete own tracking" ON user_company_tracking
  FOR DELETE USING (auth.uid() = user_id);

COMMENT ON TABLE user_company_tracking IS 'User relationship to shared companies (Feature 012)';

-- T018: Create private_companies table
CREATE TABLE IF NOT EXISTS private_companies (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  metro_area_id UUID REFERENCES metro_areas(id),
  name VARCHAR(255) NOT NULL,
  website VARCHAR(500),
  careers_url VARCHAR(500),
  address VARCHAR(500),
  latitude DECIMAL(10, 7),
  longitude DECIMAL(10, 7),
  phone VARCHAR(20),
  email VARCHAR(255),
  contact_name VARCHAR(100),
  contact_title VARCHAR(100),
  notes TEXT,
  status company_status NOT NULL DEFAULT 'not_contacted',
  priority INTEGER NOT NULL DEFAULT 3 CHECK (priority >= 1 AND priority <= 5),
  follow_up_date DATE,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  submit_to_shared BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_private_companies_user ON private_companies(user_id);
CREATE INDEX IF NOT EXISTS idx_private_companies_name_trgm ON private_companies USING gin(name gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_private_companies_metro ON private_companies(metro_area_id);

ALTER TABLE private_companies ENABLE ROW LEVEL SECURITY;

-- Users can only access their own private companies
DROP POLICY IF EXISTS "Users can view own private companies" ON private_companies;
CREATE POLICY "Users can view own private companies" ON private_companies
  FOR SELECT USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admin can view all private companies" ON private_companies;
CREATE POLICY "Admin can view all private companies" ON private_companies
  FOR SELECT USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Users can create own private companies" ON private_companies;
CREATE POLICY "Users can create own private companies" ON private_companies
  FOR INSERT WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update own private companies" ON private_companies;
CREATE POLICY "Users can update own private companies" ON private_companies
  FOR UPDATE USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can delete own private companies" ON private_companies;
CREATE POLICY "Users can delete own private companies" ON private_companies
  FOR DELETE USING (auth.uid() = user_id);

COMMENT ON TABLE private_companies IS 'User-owned companies not yet in shared registry (Feature 012)';

-- T019: Create company_contributions table
CREATE TABLE IF NOT EXISTS company_contributions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id),
  private_company_id UUID NOT NULL REFERENCES private_companies(id),
  status contribution_status NOT NULL DEFAULT 'pending',
  reviewer_id UUID,
  reviewer_notes TEXT,
  created_shared_company_id UUID,
  merged_with_company_id UUID,
  reviewed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_contributions_user ON company_contributions(user_id);
CREATE INDEX IF NOT EXISTS idx_contributions_status ON company_contributions(status);
CREATE INDEX IF NOT EXISTS idx_contributions_pending ON company_contributions(status) WHERE status = 'pending';

ALTER TABLE company_contributions ENABLE ROW LEVEL SECURITY;

-- Users can view own + admin can view all
DROP POLICY IF EXISTS "Users can view own contributions" ON company_contributions;
CREATE POLICY "Users can view own contributions" ON company_contributions
  FOR SELECT USING (
    auth.uid() = user_id OR
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Users can create contributions" ON company_contributions;
CREATE POLICY "Users can create contributions" ON company_contributions
  FOR INSERT WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admin can update contributions" ON company_contributions;
CREATE POLICY "Admin can update contributions" ON company_contributions
  FOR UPDATE USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

COMMENT ON TABLE company_contributions IS 'Pending submissions to shared registry (Feature 012)';

-- T020: Create company_edit_suggestions table
CREATE TABLE IF NOT EXISTS company_edit_suggestions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id),
  shared_company_id UUID NOT NULL REFERENCES shared_companies(id),
  location_id UUID REFERENCES company_locations(id),
  field_name VARCHAR(50) NOT NULL,
  old_value TEXT,
  new_value TEXT NOT NULL,
  reason TEXT,
  status contribution_status NOT NULL DEFAULT 'pending',
  reviewer_id UUID,
  reviewer_notes TEXT,
  reviewed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_edit_suggestions_user ON company_edit_suggestions(user_id);
CREATE INDEX IF NOT EXISTS idx_edit_suggestions_company ON company_edit_suggestions(shared_company_id);
CREATE INDEX IF NOT EXISTS idx_edit_suggestions_pending ON company_edit_suggestions(status) WHERE status = 'pending';

-- #81: field_name is used as a COLUMN NAME when an admin approves the
-- suggestion, so only allowlisted fields may be stored. Mirrors
-- EDIT_SUGGESTION_FIELDS in src/types/company.ts. NOT VALID: existing rows
-- are left alone; every new INSERT/UPDATE is checked.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'company_edit_suggestions_field_name_allowlist'
      AND conrelid = 'public.company_edit_suggestions'::regclass
  ) THEN
    ALTER TABLE company_edit_suggestions
      ADD CONSTRAINT company_edit_suggestions_field_name_allowlist
      CHECK (field_name IN ('phone', 'email', 'contact_name', 'website', 'careers_url'))
      NOT VALID;
  END IF;
END $$;

ALTER TABLE company_edit_suggestions ENABLE ROW LEVEL SECURITY;

-- Users can view own + admin can view all
DROP POLICY IF EXISTS "Users can view own suggestions" ON company_edit_suggestions;
CREATE POLICY "Users can view own suggestions" ON company_edit_suggestions
  FOR SELECT USING (
    auth.uid() = user_id OR
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Users can create suggestions" ON company_edit_suggestions;
CREATE POLICY "Users can create suggestions" ON company_edit_suggestions
  FOR INSERT WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admin can update suggestions" ON company_edit_suggestions;
CREATE POLICY "Admin can update suggestions" ON company_edit_suggestions
  FOR UPDATE USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

COMMENT ON TABLE company_edit_suggestions IS 'Pending data corrections for shared companies (Feature 012)';

-- T022: Create user_companies_unified view
DROP VIEW IF EXISTS user_companies_unified;
-- View uses security_invoker to respect RLS on underlying tables
-- Updated Feature 014: Pull contact info from company_locations (HQ), with user overrides
CREATE OR REPLACE VIEW user_companies_unified
WITH (security_invoker = true) AS
SELECT
  CAST('shared' AS text) as source,
  sc.id as company_id,
  CAST(NULL AS uuid) as private_company_id,
  uct.id as tracking_id,
  sc.name,
  sc.website,
  sc.careers_url,
  COALESCE(cl.address, hq.address, '') as address,
  COALESCE(cl.latitude, hq.latitude, 0) as latitude,
  COALESCE(cl.longitude, hq.longitude, 0) as longitude,
  COALESCE(cl.phone, hq.phone, '') as phone,
  COALESCE(cl.email, hq.email, '') as email,
  -- Feature 014: Prefer company_locations contact, then user override, then HQ contact
  COALESCE(uct.contact_name, cl.contact_name, hq.contact_name, '') as contact_name,
  COALESCE(uct.contact_title, cl.contact_title, hq.contact_title, '') as contact_title,
  uct.notes,
  uct.status,
  uct.priority,
  uct.follow_up_date,
  uct.is_active,
  sc.is_verified,
  uct.user_id,
  uct.created_at,
  uct.updated_at
FROM user_company_tracking uct
JOIN shared_companies sc ON uct.shared_company_id = sc.id
LEFT JOIN company_locations cl ON uct.location_id = cl.id
-- Feature 014: Also join headquarters location for fallback contact info
LEFT JOIN company_locations hq ON hq.shared_company_id = sc.id AND hq.is_headquarters = true

UNION ALL

SELECT
  CAST('private' AS text) as source,
  CAST(NULL AS uuid) as company_id,
  pc.id as private_company_id,
  CAST(NULL AS uuid) as tracking_id,
  pc.name,
  pc.website,
  pc.careers_url,
  COALESCE(pc.address, '') as address,
  COALESCE(pc.latitude, 0) as latitude,
  COALESCE(pc.longitude, 0) as longitude,
  COALESCE(pc.phone, '') as phone,
  COALESCE(pc.email, '') as email,
  COALESCE(pc.contact_name, '') as contact_name,
  COALESCE(pc.contact_title, '') as contact_title,
  pc.notes,
  pc.status,
  pc.priority,
  pc.follow_up_date,
  pc.is_active,
  false as is_verified,
  pc.user_id,
  pc.created_at,
  pc.updated_at
FROM private_companies pc;

COMMENT ON VIEW user_companies_unified IS 'Unified view combining shared tracking + private companies (Feature 012)';

-- T023: Create assign_metro_area trigger function
CREATE OR REPLACE FUNCTION assign_metro_area()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.latitude IS NOT NULL AND NEW.longitude IS NOT NULL THEN
    SELECT id INTO NEW.metro_area_id
    FROM metro_areas
    WHERE ST_DWithin(
      CAST(ST_SetSRID(ST_Point(NEW.longitude, NEW.latitude), 4326) AS geography),
      CAST(ST_SetSRID(ST_Point(center_lng, center_lat), 4326) AS geography),
      radius_miles * 1609.34  -- Convert miles to meters
    )
    ORDER BY ST_Distance(
      CAST(ST_SetSRID(ST_Point(NEW.longitude, NEW.latitude), 4326) AS geography),
      CAST(ST_SetSRID(ST_Point(center_lng, center_lat), 4326) AS geography)
    )
    LIMIT 1;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_private_company_metro_area ON private_companies;
CREATE TRIGGER trg_private_company_metro_area
  BEFORE INSERT OR UPDATE ON private_companies
  FOR EACH ROW
  EXECUTE FUNCTION assign_metro_area();

COMMENT ON FUNCTION assign_metro_area() IS 'Auto-infer metro_area_id from coordinates (Feature 012)';

-- T024: Create update_updated_at triggers for new tables
DROP TRIGGER IF EXISTS trg_shared_companies_updated_at ON shared_companies;
CREATE TRIGGER trg_shared_companies_updated_at
  BEFORE UPDATE ON shared_companies
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS trg_user_company_tracking_updated_at ON user_company_tracking;
CREATE TRIGGER trg_user_company_tracking_updated_at
  BEFORE UPDATE ON user_company_tracking
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS trg_private_companies_updated_at ON private_companies;
CREATE TRIGGER trg_private_companies_updated_at
  BEFORE UPDATE ON private_companies
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

-- T025: Insert Cleveland, TN metro area
INSERT INTO metro_areas (name, state, center_lat, center_lng, radius_miles)
VALUES ('Cleveland, TN', 'TN', 35.1595, -84.8707, 30)
ON CONFLICT (name, state) DO NOTHING;

-- T071: Create find_similar_companies RPC function for match detection
DROP FUNCTION IF EXISTS find_similar_companies(text,numeric,numeric,text);
DROP FUNCTION IF EXISTS find_similar_companies(text,decimal,decimal,text);
CREATE OR REPLACE FUNCTION find_similar_companies(
  p_company_name TEXT,
  p_latitude DECIMAL DEFAULT NULL,
  p_longitude DECIMAL DEFAULT NULL,
  p_website_domain TEXT DEFAULT NULL
)
RETURNS TABLE (
  company_id UUID,
  company_name TEXT,
  website TEXT,
  careers_url TEXT,
  is_verified BOOLEAN,
  location_id UUID,
  address TEXT,
  distance_miles DECIMAL,
  name_similarity DECIMAL,
  domain_match BOOLEAN,
  confidence TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  similarity_threshold DECIMAL := 0.3;
  proximity_miles DECIMAL := 5.0;
BEGIN
  RETURN QUERY
  SELECT
    sc.id as company_id,
    CAST(sc.name AS TEXT) as company_name,
    CAST(sc.website AS TEXT) as website,
    CAST(sc.careers_url AS TEXT) as careers_url,
    sc.is_verified,
    cl.id as location_id,
    CAST(cl.address AS TEXT) as address,
    CASE
      WHEN p_latitude IS NOT NULL AND p_longitude IS NOT NULL AND cl.latitude IS NOT NULL THEN
        ROUND(CAST(ST_Distance(
          CAST(ST_SetSRID(ST_Point(p_longitude, p_latitude), 4326) AS geography),
          CAST(ST_SetSRID(ST_Point(cl.longitude, cl.latitude), 4326) AS geography)
        ) / 1609.34 AS decimal), 2)
      ELSE NULL
    END as distance_miles,
    ROUND(CAST(similarity(sc.name, p_company_name) AS decimal), 3) as name_similarity,
    CASE
      WHEN p_website_domain IS NOT NULL AND sc.website IS NOT NULL
           AND sc.website ILIKE '%' || p_website_domain || '%'
      THEN TRUE
      ELSE FALSE
    END as domain_match,
    CASE
      WHEN similarity(sc.name, p_company_name) >= 0.7 THEN 'high'
      WHEN p_website_domain IS NOT NULL AND sc.website ILIKE '%' || p_website_domain || '%' THEN 'high'
      WHEN similarity(sc.name, p_company_name) >= 0.4 THEN 'medium'
      ELSE 'low'
    END as confidence
  FROM shared_companies sc
  LEFT JOIN company_locations cl ON cl.shared_company_id = sc.id
  WHERE similarity(sc.name, p_company_name) >= similarity_threshold
     OR (p_latitude IS NOT NULL AND p_longitude IS NOT NULL AND cl.latitude IS NOT NULL AND
         ST_DWithin(
           CAST(ST_SetSRID(ST_Point(p_longitude, p_latitude), 4326) AS geography),
           CAST(ST_SetSRID(ST_Point(cl.longitude, cl.latitude), 4326) AS geography),
           proximity_miles * 1609.34
         ))
     OR (p_website_domain IS NOT NULL AND sc.website ILIKE '%' || p_website_domain || '%')
  ORDER BY name_similarity DESC, distance_miles ASC NULLS LAST
  LIMIT 10;
END;
$$;

COMMENT ON FUNCTION find_similar_companies IS 'Match detection using fuzzy name + proximity + domain (Feature 012)';

-- Grant permissions for new tables
GRANT SELECT ON metro_areas TO authenticated;
GRANT SELECT ON shared_companies TO authenticated;
GRANT SELECT ON company_locations TO authenticated;
GRANT ALL ON user_company_tracking TO authenticated;
GRANT ALL ON private_companies TO authenticated;
GRANT ALL ON company_contributions TO authenticated;
GRANT ALL ON company_edit_suggestions TO authenticated;
GRANT SELECT ON user_companies_unified TO authenticated;

GRANT ALL ON metro_areas TO service_role;
GRANT ALL ON shared_companies TO service_role;
GRANT ALL ON company_locations TO service_role;
GRANT ALL ON user_company_tracking TO service_role;
GRANT ALL ON private_companies TO service_role;
GRANT ALL ON company_contributions TO service_role;
GRANT ALL ON company_edit_suggestions TO service_role;

-- Auto-assign user_profiles.metro_area_id from the user's home coordinates.
-- Home coordinates live on user_home_locations (see PART 11), so this fires
-- there and writes across to user_profiles. SECURITY DEFINER, so it can set
-- metro_area_id even though `authenticated` has no UPDATE grant on that column.
CREATE OR REPLACE FUNCTION assign_user_metro_area()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_metro_area_id UUID;
BEGIN
  IF NEW.home_latitude IS NOT NULL AND NEW.home_longitude IS NOT NULL THEN
    SELECT id INTO v_metro_area_id
    FROM metro_areas
    WHERE ST_DWithin(
      CAST(ST_SetSRID(ST_Point(NEW.home_longitude, NEW.home_latitude), 4326) AS geography),
      CAST(ST_SetSRID(ST_Point(center_lng, center_lat), 4326) AS geography),
      radius_miles * 1609.34  -- Convert miles to meters
    )
    ORDER BY ST_Distance(
      CAST(ST_SetSRID(ST_Point(NEW.home_longitude, NEW.home_latitude), 4326) AS geography),
      CAST(ST_SetSRID(ST_Point(center_lng, center_lat), 4326) AS geography)
    )
    LIMIT 1;

    IF v_metro_area_id IS NOT NULL THEN
      UPDATE user_profiles
      SET metro_area_id = v_metro_area_id
      WHERE id = NEW.user_id
        AND metro_area_id IS DISTINCT FROM v_metro_area_id;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION assign_user_metro_area() IS 'Auto-assign user_profiles.metro_area_id from home coordinates (Feature 012)';

-- AFTER, not BEFORE: this writes to a different table than the one it fires on.
DROP TRIGGER IF EXISTS trg_assign_user_metro_area ON user_profiles;
DROP TRIGGER IF EXISTS trg_assign_user_metro_area ON user_home_locations;
CREATE TRIGGER trg_assign_user_metro_area
  AFTER INSERT OR UPDATE OF home_latitude, home_longitude ON user_home_locations
  FOR EACH ROW
  EXECUTE FUNCTION assign_user_metro_area();

-- Migrate any pre-existing home data off user_profiles, then drop the columns.
-- Guarded so this is a no-op on a fresh database and idempotent on re-run.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'user_profiles'
      AND column_name = 'home_address'
  ) THEN
    INSERT INTO user_home_locations (user_id, home_address, home_latitude, home_longitude, distance_radius_miles)
    SELECT id, home_address, home_latitude, home_longitude, distance_radius_miles
    FROM user_profiles
    WHERE home_address IS NOT NULL
       OR home_latitude IS NOT NULL
       OR home_longitude IS NOT NULL
    ON CONFLICT (user_id) DO NOTHING;
  END IF;
END $$;

ALTER TABLE user_profiles
  DROP COLUMN IF EXISTS home_address,
  DROP COLUMN IF EXISTS home_latitude,
  DROP COLUMN IF EXISTS home_longitude,
  DROP COLUMN IF EXISTS distance_radius_miles;

-- T091: Create seed_user_companies function to auto-create tracking for new users
-- Updated: Also fires on UPDATE when metro_area_id is set for the first time
CREATE OR REPLACE FUNCTION seed_user_companies()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- Auto-create tracking records for seed companies in user's metro area
  -- Only seed when metro_area_id transitions from NULL to a value
  -- This prevents re-seeding when user changes metro areas
  IF NEW.metro_area_id IS NOT NULL AND (OLD IS NULL OR OLD.metro_area_id IS NULL) THEN
    INSERT INTO user_company_tracking (user_id, shared_company_id, status, priority, is_active)
    SELECT
      NEW.id,
      sc.id,
      'not_contacted',
      COALESCE(sc.default_priority, 3),  -- Use company's default priority (Feature 014)
      true
    FROM shared_companies sc
    WHERE sc.metro_area_id = NEW.metro_area_id
      AND sc.is_seed = true
      AND sc.is_verified = true
    ON CONFLICT DO NOTHING;  -- Ignore if already tracking
  END IF;
  RETURN NEW;
END;
$$;

-- T091: Trigger to auto-seed companies on user profile creation or home location update
-- Note: Uses AFTER INSERT OR UPDATE (not UPDATE OF metro_area_id) because metro_area_id
-- is set by the assign_user_metro_area BEFORE trigger, not by the UPDATE statement itself
DROP TRIGGER IF EXISTS trg_seed_user_companies ON user_profiles;
CREATE TRIGGER trg_seed_user_companies
  AFTER INSERT OR UPDATE ON user_profiles
  FOR EACH ROW
  EXECUTE FUNCTION seed_user_companies();

COMMENT ON FUNCTION seed_user_companies() IS 'Auto-create tracking for seed companies when user signs up or sets home location (Feature 012 US4)';

-- T091: Helper function to get metro areas with seed company counts
CREATE OR REPLACE FUNCTION get_metro_areas_with_seed_count()
RETURNS TABLE (
  id UUID,
  name TEXT,
  seed_company_count BIGINT
)
LANGUAGE SQL
STABLE
SET search_path = public
AS $$
  SELECT
    ma.id,
    ma.name,
    COUNT(sc.id) as seed_company_count
  FROM metro_areas ma
  LEFT JOIN shared_companies sc ON sc.metro_area_id = ma.id
    AND sc.is_seed = true
    AND sc.is_verified = true
  GROUP BY ma.id, ma.name
  HAVING COUNT(sc.id) > 0
  ORDER BY ma.name;
$$;

COMMENT ON FUNCTION get_metro_areas_with_seed_count() IS 'Get metro areas that have seed data available (Feature 012 US4)';

-- ============================================================================
-- END FEATURE 012: Multi-Tenant Company Data Model
-- ============================================================================

-- ============================================================================
-- FEATURE 014: Job Applications and Data Quality Fix
-- Fixes broken FK from Feature 012 migration
-- ============================================================================

-- T003: contact_name and contact_title columns already in initial company_locations table definition
COMMENT ON COLUMN company_locations.contact_name IS 'Primary contact name at this location (Feature 014)';
COMMENT ON COLUMN company_locations.contact_title IS 'Primary contact job title (Feature 014)';

-- T004: Fix job_applications foreign keys
-- Step 1: Drop broken FK constraint to deleted companies table
ALTER TABLE job_applications
  DROP CONSTRAINT IF EXISTS job_applications_company_id_fkey;

-- Step 2: Drop broken column (was referencing deleted 'companies' table)
ALTER TABLE job_applications
  DROP COLUMN IF EXISTS company_id;

-- Step 3: Add new columns for multi-tenant architecture
ALTER TABLE job_applications
  ADD COLUMN IF NOT EXISTS shared_company_id UUID REFERENCES shared_companies(id) ON DELETE CASCADE,
  ADD COLUMN IF NOT EXISTS private_company_id UUID REFERENCES private_companies(id) ON DELETE CASCADE;

-- Step 4: Add CHECK constraint - exactly one company reference must be set
-- Use DO block to make idempotent
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'job_applications_company_ref_check'
  ) THEN
    ALTER TABLE job_applications
      ADD CONSTRAINT job_applications_company_ref_check
      CHECK (
        (shared_company_id IS NOT NULL AND private_company_id IS NULL) OR
        (shared_company_id IS NULL AND private_company_id IS NOT NULL)
      );
  END IF;
END $$;

-- Step 5: Add partial indexes for efficient querying
CREATE INDEX IF NOT EXISTS idx_job_applications_shared_company
  ON job_applications(shared_company_id) WHERE shared_company_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_job_applications_private_company
  ON job_applications(private_company_id) WHERE private_company_id IS NOT NULL;

-- Step 6: Drop old index that referenced company_id
DROP INDEX IF EXISTS idx_job_applications_company;

COMMENT ON COLUMN job_applications.shared_company_id IS 'FK to shared_companies for community companies (Feature 014)';
COMMENT ON COLUMN job_applications.private_company_id IS 'FK to private_companies for user-created companies (Feature 014)';

-- PostgREST needs a FK to user_profiles (not just auth.users) for join queries.
-- Guarded: a bare ADD CONSTRAINT is not idempotent, so re-applying this file to
-- an existing database failed here with 42710 (constraint already exists).
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'job_applications_user_id_profile_fkey'
      AND conrelid = 'public.job_applications'::regclass
  ) THEN
    ALTER TABLE job_applications
      ADD CONSTRAINT job_applications_user_id_profile_fkey
      FOREIGN KEY (user_id) REFERENCES public.user_profiles(id)
      NOT VALID;  -- NOT VALID: don't block on orphan rows; enforce on new inserts
  END IF;
END $$;

-- T005: Update RLS policies for job_applications (ensure they work with new schema)
-- Policies already exist from original table creation, just verify they use user_id correctly
-- The existing policies use auth.uid() = user_id which is correct for multi-tenant isolation

-- ============================================================================
-- END FEATURE 014: Job Applications and Data Quality Fix
-- ============================================================================

-- ============================================================================
-- FEATURE 041: Bicycle Route Planning
-- Created: 2025-12-08
-- Purpose: Enable users to create, save, and manage cycling routes with
--          company associations, next-ride planning, and map tile providers
-- ============================================================================

-- T001: Create map_tile_providers table
CREATE TABLE IF NOT EXISTS map_tile_providers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name VARCHAR(50) NOT NULL UNIQUE,
  display_name VARCHAR(100) NOT NULL,
  url_template TEXT NOT NULL,
  attribution TEXT NOT NULL,
  max_zoom INTEGER NOT NULL DEFAULT 18,
  is_cycling_optimized BOOLEAN NOT NULL DEFAULT FALSE,
  requires_api_key BOOLEAN NOT NULL DEFAULT FALSE,
  is_enabled BOOLEAN NOT NULL DEFAULT TRUE,
  priority INTEGER NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE map_tile_providers IS 'Configuration for available map tile sources (Feature 041)';

-- RLS for map_tile_providers (public read, admin write)
ALTER TABLE map_tile_providers ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'map_tile_providers' AND policyname = 'map_tile_providers_select'
  ) THEN
    CREATE POLICY map_tile_providers_select ON map_tile_providers FOR SELECT USING (true);
  END IF;
END $$;

-- T001: Create bicycle_routes table
CREATE TABLE IF NOT EXISTS bicycle_routes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  metro_area_id UUID REFERENCES metro_areas(id) ON DELETE SET NULL,
  name VARCHAR(100) NOT NULL CHECK (char_length(name) >= 1),
  description TEXT CHECK (description IS NULL OR char_length(description) <= 1000),
  color VARCHAR(7) NOT NULL DEFAULT '#3B82F6' CHECK (color ~ '^#[0-9A-Fa-f]{6}$'),
  start_address TEXT,
  start_latitude DECIMAL(10,8) CHECK (start_latitude IS NULL OR (start_latitude >= -90 AND start_latitude <= 90)),
  start_longitude DECIMAL(11,8) CHECK (start_longitude IS NULL OR (start_longitude >= -180 AND start_longitude <= 180)),
  end_address TEXT,
  end_latitude DECIMAL(10,8) CHECK (end_latitude IS NULL OR (end_latitude >= -90 AND end_latitude <= 90)),
  end_longitude DECIMAL(11,8) CHECK (end_longitude IS NULL OR (end_longitude >= -180 AND end_longitude <= 180)),
  route_geometry JSONB,
  distance_miles DECIMAL(8,2),
  estimated_time_minutes INTEGER,
  is_system_route BOOLEAN NOT NULL DEFAULT FALSE,
  source_name VARCHAR(100),
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE bicycle_routes IS 'User-defined and system bicycle routes with GeoJSON geometry (Feature 041)';

-- Indexes for bicycle_routes
CREATE INDEX IF NOT EXISTS idx_bicycle_routes_user ON bicycle_routes(user_id);
CREATE INDEX IF NOT EXISTS idx_bicycle_routes_metro ON bicycle_routes(metro_area_id);
CREATE INDEX IF NOT EXISTS idx_bicycle_routes_system ON bicycle_routes(is_system_route) WHERE is_system_route = TRUE;
CREATE INDEX IF NOT EXISTS idx_bicycle_routes_active ON bicycle_routes(user_id, is_active);

-- RLS for bicycle_routes
ALTER TABLE bicycle_routes ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'bicycle_routes' AND policyname = 'bicycle_routes_select'
  ) THEN
    CREATE POLICY bicycle_routes_select ON bicycle_routes FOR SELECT
      USING (auth.uid() = user_id OR is_system_route = TRUE);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'bicycle_routes' AND policyname = 'bicycle_routes_insert'
  ) THEN
    CREATE POLICY bicycle_routes_insert ON bicycle_routes FOR INSERT
      WITH CHECK (auth.uid() = user_id AND is_system_route = FALSE);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'bicycle_routes' AND policyname = 'bicycle_routes_update'
  ) THEN
    CREATE POLICY bicycle_routes_update ON bicycle_routes FOR UPDATE
      USING (auth.uid() = user_id AND is_system_route = FALSE);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'bicycle_routes' AND policyname = 'bicycle_routes_delete'
  ) THEN
    CREATE POLICY bicycle_routes_delete ON bicycle_routes FOR DELETE
      USING (auth.uid() = user_id AND is_system_route = FALSE);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'bicycle_routes' AND policyname = 'bicycle_routes_admin_select'
  ) THEN
    CREATE POLICY bicycle_routes_admin_select ON bicycle_routes FOR SELECT
      USING (EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true));
  END IF;
END $$;

-- T001: Create route_companies junction table
CREATE TABLE IF NOT EXISTS route_companies (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  route_id UUID NOT NULL REFERENCES bicycle_routes(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  shared_company_id UUID REFERENCES shared_companies(id) ON DELETE CASCADE,
  private_company_id UUID REFERENCES private_companies(id) ON DELETE CASCADE,
  tracking_id UUID REFERENCES user_company_tracking(id) ON DELETE CASCADE,
  sequence_order INTEGER NOT NULL DEFAULT 0,
  visit_on_next_ride BOOLEAN NOT NULL DEFAULT FALSE,
  distance_from_start_miles DECIMAL(8,2),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE route_companies IS 'Junction table linking routes to companies with ordering (Feature 041)';

-- Constraint: exactly one company reference must be set
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'route_companies_company_ref_check'
  ) THEN
    ALTER TABLE route_companies
      ADD CONSTRAINT route_companies_company_ref_check
      CHECK (
        (shared_company_id IS NOT NULL AND private_company_id IS NULL) OR
        (shared_company_id IS NULL AND private_company_id IS NOT NULL)
      );
  END IF;
END $$;

-- Unique constraint for route-company combination
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'route_companies_unique_association'
  ) THEN
    ALTER TABLE route_companies
      ADD CONSTRAINT route_companies_unique_association
      UNIQUE (route_id, shared_company_id, private_company_id);
  END IF;
END $$;

-- Indexes for route_companies
CREATE INDEX IF NOT EXISTS idx_route_companies_route ON route_companies(route_id, sequence_order);
CREATE INDEX IF NOT EXISTS idx_route_companies_user ON route_companies(user_id);
CREATE INDEX IF NOT EXISTS idx_route_companies_shared ON route_companies(shared_company_id) WHERE shared_company_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_route_companies_private ON route_companies(private_company_id) WHERE private_company_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_route_companies_next_ride ON route_companies(user_id, visit_on_next_ride) WHERE visit_on_next_ride = TRUE;

-- RLS for route_companies
ALTER TABLE route_companies ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'route_companies' AND policyname = 'route_companies_all'
  ) THEN
    CREATE POLICY route_companies_all ON route_companies FOR ALL
      USING (auth.uid() = user_id);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'route_companies' AND policyname = 'route_companies_admin_select'
  ) THEN
    CREATE POLICY route_companies_admin_select ON route_companies FOR SELECT
      USING (EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true));
  END IF;
END $$;

-- T001: Create active_route_planning table (one active route per user)
CREATE TABLE IF NOT EXISTS active_route_planning (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL UNIQUE REFERENCES auth.users(id) ON DELETE CASCADE,
  route_id UUID NOT NULL REFERENCES bicycle_routes(id) ON DELETE CASCADE,
  started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  last_modified_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE active_route_planning IS 'Tracks users current route being planned - one per user (Feature 041)';

-- RLS for active_route_planning
ALTER TABLE active_route_planning ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE tablename = 'active_route_planning' AND policyname = 'active_route_planning_all'
  ) THEN
    CREATE POLICY active_route_planning_all ON active_route_planning FOR ALL
      USING (auth.uid() = user_id);
  END IF;
END $$;

-- Feature 046: Route Optimization - Add start/end type and round-trip columns
ALTER TABLE bicycle_routes
ADD COLUMN IF NOT EXISTS start_type TEXT DEFAULT 'home' CHECK (start_type IN ('home', 'custom')),
ADD COLUMN IF NOT EXISTS end_type TEXT DEFAULT 'home' CHECK (end_type IN ('home', 'custom')),
ADD COLUMN IF NOT EXISTS is_round_trip BOOLEAN DEFAULT true,
ADD COLUMN IF NOT EXISTS last_optimized_at TIMESTAMPTZ;

COMMENT ON COLUMN bicycle_routes.start_type IS 'Whether start uses home location or custom coordinates (Feature 046)';
COMMENT ON COLUMN bicycle_routes.end_type IS 'Whether end uses home location or custom coordinates (Feature 046)';
COMMENT ON COLUMN bicycle_routes.is_round_trip IS 'True if route returns to start point (Feature 046)';
COMMENT ON COLUMN bicycle_routes.last_optimized_at IS 'Timestamp of last TSP optimization (Feature 046)';

-- T004: Seed map_tile_providers with default providers
INSERT INTO map_tile_providers (name, display_name, url_template, attribution, max_zoom, is_cycling_optimized, requires_api_key, priority)
VALUES
  ('osm', 'OpenStreetMap', 'https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png', '© OpenStreetMap contributors', 19, FALSE, FALSE, 0),
  ('cyclosm', 'CyclOSM', 'https://{s}.tile-cyclosm.openstreetmap.fr/cyclosm/{z}/{x}/{y}.png', '© CyclOSM | Map data © OpenStreetMap contributors', 20, TRUE, FALSE, 15),
  ('opencyclemap', 'OpenCycleMap', 'https://{s}.tile.thunderforest.com/cycle/{z}/{x}/{y}.png?apikey={apikey}', '© Thunderforest, OpenStreetMap contributors', 22, TRUE, TRUE, 10),
  ('thunderforest_outdoors', 'Outdoors', 'https://{s}.tile.thunderforest.com/outdoors/{z}/{x}/{y}.png?apikey={apikey}', '© Thunderforest, OpenStreetMap contributors', 22, TRUE, TRUE, 5)
ON CONFLICT (name) DO NOTHING;

-- T005: Seed Cleveland GreenWay system route
-- Note: This is a system route visible to all users in the Cleveland/Bradley County area
-- Coordinates trace the 4.2-mile paved trail from Mohawk Drive to Willow Street
INSERT INTO bicycle_routes (
  user_id,
  metro_area_id,
  name,
  description,
  color,
  start_address,
  start_latitude,
  start_longitude,
  end_address,
  end_latitude,
  end_longitude,
  route_geometry,
  distance_miles,
  estimated_time_minutes,
  is_system_route,
  source_name
)
SELECT
  (SELECT id FROM auth.users LIMIT 1), -- Will be updated to admin user or system user
  (SELECT id FROM metro_areas WHERE name ILIKE '%cleveland%' OR name ILIKE '%bradley%' LIMIT 1),
  'Cleveland GreenWay',
  'A 4.2-mile paved multi-use trail connecting Mohawk Drive to Willow Street in Cleveland, TN. Features 9 access points, creek crossings, and connections to downtown Cleveland.',
  '#10B981', -- Emerald green for trail
  'Mohawk Drive Trailhead, Cleveland, TN',
  35.1667,
  -84.8667,
  'Willow Street Trailhead, Cleveland, TN',
  35.1333,
  -84.8833,
  '{"type": "LineString", "coordinates": [[-84.8667, 35.1667], [-84.8700, 35.1600], [-84.8750, 35.1500], [-84.8800, 35.1400], [-84.8833, 35.1333]]}'::jsonb,
  4.2,
  25,
  TRUE,
  'Cleveland GreenWay Coalition'
WHERE NOT EXISTS (
  SELECT 1 FROM bicycle_routes WHERE name = 'Cleveland GreenWay' AND is_system_route = TRUE
);

-- Function to update bicycle_routes.updated_at on changes
CREATE OR REPLACE FUNCTION update_bicycle_routes_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.updated_at = NOW();
  RETURN NEW;
END;
$$;

-- Trigger for bicycle_routes.updated_at
DROP TRIGGER IF EXISTS bicycle_routes_updated_at ON bicycle_routes;
CREATE TRIGGER bicycle_routes_updated_at
  BEFORE UPDATE ON bicycle_routes
  FOR EACH ROW
  EXECUTE FUNCTION update_bicycle_routes_updated_at();

-- Function to update active_route_planning.last_modified_at on changes
CREATE OR REPLACE FUNCTION update_active_route_planning_modified()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.last_modified_at = NOW();
  RETURN NEW;
END;
$$;

-- Trigger for active_route_planning.last_modified_at
DROP TRIGGER IF EXISTS active_route_planning_modified ON active_route_planning;
CREATE TRIGGER active_route_planning_modified
  BEFORE UPDATE ON active_route_planning
  FOR EACH ROW
  EXECUTE FUNCTION update_active_route_planning_modified();

-- ============================================================================
-- END FEATURE 041: Bicycle Route Planning
-- ============================================================================

-- ============================================================================
-- SECURITY: Audit Log Cleanup (90-day retention)
-- ============================================================================
-- Automatically delete audit logs older than 90 days to:
-- 1. Comply with data retention policies
-- 2. Prevent unbounded table growth
-- 3. Reduce storage costs
--
-- Usage: Call manually or schedule via pg_cron:
--   SELECT cleanup_old_audit_logs();
-- ============================================================================

-- Drop old version first (signature change: void -> TABLE)
DROP FUNCTION IF EXISTS cleanup_old_audit_logs();

CREATE OR REPLACE FUNCTION cleanup_old_audit_logs()
RETURNS TABLE(deleted_count bigint)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  rows_deleted bigint;
BEGIN
  DELETE FROM auth_audit_logs
  WHERE created_at < NOW() - INTERVAL '90 days';

  GET DIAGNOSTICS rows_deleted = ROW_COUNT;

  RETURN QUERY SELECT rows_deleted;
END;
$$;

COMMENT ON FUNCTION cleanup_old_audit_logs() IS 'Deletes auth_audit_logs older than 90 days. Returns count of deleted rows. Call daily via pg_cron or GitHub Action.';

-- Note: To schedule automatic cleanup with pg_cron (requires extension enabled in Supabase dashboard):
-- SELECT cron.schedule('cleanup-audit-logs', '0 3 * * *', 'SELECT cleanup_old_audit_logs()');
-- This runs daily at 3 AM UTC

-- ============================================================================
-- END SECURITY: Audit Log Cleanup
-- ============================================================================

-- ============================================================================
-- FEATURE 063: Employer Dashboard
-- Created: 2026-02-18
-- Purpose: Support employer role with dashboard access and company links
-- ============================================================================

-- T001: Add role column to user_profiles (default 'worker')
ALTER TABLE user_profiles
  ADD COLUMN IF NOT EXISTS role TEXT NOT NULL DEFAULT 'worker'
  CHECK (role IN ('worker', 'employer', 'admin'));

CREATE INDEX IF NOT EXISTS idx_user_profiles_role ON user_profiles(role);

COMMENT ON COLUMN user_profiles.role IS 'User role: worker (default), employer, or admin (Feature 063)';

-- T002: Create employer_company_links table
CREATE TABLE IF NOT EXISTS employer_company_links (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  shared_company_id UUID NOT NULL REFERENCES shared_companies(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT unique_employer_company UNIQUE (user_id, shared_company_id)
);

CREATE INDEX IF NOT EXISTS idx_employer_company_links_user ON employer_company_links(user_id);
CREATE INDEX IF NOT EXISTS idx_employer_company_links_company ON employer_company_links(shared_company_id);

-- Enable RLS
ALTER TABLE employer_company_links ENABLE ROW LEVEL SECURITY;

-- RLS Policies: Employers can only see their own links
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'employer_company_links'
                 AND policyname = 'Employers can view own links') THEN
    CREATE POLICY "Employers can view own links" ON employer_company_links
      FOR SELECT USING (auth.uid() = user_id);
  END IF;
END $$;

-- Grant access
GRANT SELECT ON employer_company_links TO authenticated;
GRANT ALL ON employer_company_links TO service_role;

-- T003: Employer access to applications.
--
-- job_applications is the JOB SEEKER's private hunt tracker. `notes` is their
-- own free text about the employer ("manager seemed sketchy, this is my backup
-- option"), and `priority` is their private ranking of it.
--
-- Employers used to reach this table through two row-level policies. That was
-- wrong in both directions:
--   * SELECT — RLS is row-level, so "employers may see applications to their
--     company" necessarily exposed EVERY column of those rows, including notes.
--     Nothing in the worker UI disclosed that.
--   * UPDATE — with no WITH CHECK and a table-wide GRANT ALL, an employer could
--     rewrite or blank any column of a seeker's row, not just advance status.
--
-- Employers and job seekers are both the `authenticated` role, so column-level
-- GRANTs cannot separate them. The fix is to take employers off the base table
-- entirely: a view for reads (notes excluded by construction) and a narrow
-- SECURITY DEFINER function for the one write they legitimately need.
DROP POLICY IF EXISTS "Employers can view applications for linked companies" ON job_applications;
DROP POLICY IF EXISTS "Employers can update applications for linked companies" ON job_applications;

-- The employer view and status RPC are defined near the END of this file,
-- after job_applications.resume_id exists (Feature: worker resumes).
-- Search: 'FEATURE 063 (continued): employer access objects'.

COMMENT ON TABLE employer_company_links IS 'Links employer users to shared companies they manage (Feature 063)';

-- ============================================================================
-- END FEATURE 063: Employer Dashboard
-- ============================================================================

-- ============================================================================
-- FEATURE 063b: Role Persistence Through Signup
-- Created: 2026-02-27
-- Purpose: OAuth callback can set role post-redirect; admin never self-assignable
-- ============================================================================

-- Self-service role change (worker <-> employer only). The OAuth signup path
-- can't pass metadata to the create_user_profile trigger, so the callback page
-- calls this RPC after the session is established. Server-side enforcement:
-- admin is never self-assignable via this function.
CREATE OR REPLACE FUNCTION set_own_role(p_role TEXT)
RETURNS VOID
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
BEGIN
  IF p_role NOT IN ('worker', 'employer') THEN
    RAISE EXCEPTION 'Invalid role: %. Only worker or employer allowed.', p_role;
  END IF;

  UPDATE public.user_profiles
  SET role = p_role, updated_at = NOW()
  WHERE id = auth.uid();

  IF NOT FOUND THEN
    RAISE EXCEPTION 'No profile for user %', auth.uid();
  END IF;
END;
$$;

GRANT EXECUTE ON FUNCTION set_own_role(TEXT) TO authenticated;

COMMENT ON FUNCTION set_own_role(TEXT) IS
  'Self-service role switch for OAuth callback. Rejects admin; worker/employer only (Feature 063b).';

-- Defence in depth for the privilege columns.
--
-- The column-scoped GRANT in PART 7 is the actual control. This trigger exists
-- so that if someone later re-adds a blanket `GRANT UPDATE ON user_profiles`,
-- privilege escalation does not silently become possible again — the grant is
-- easy to widen by accident, and nothing else would notice.
--
-- current_user is the discriminator: under PostgREST it is 'authenticated',
-- while inside a SECURITY DEFINER function (set_own_role, assign_user_metro_area)
-- it is the function owner, so the sanctioned paths still work.
CREATE OR REPLACE FUNCTION enforce_user_profile_privileged_columns()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    IF NEW.is_admin IS DISTINCT FROM OLD.is_admin THEN
      RAISE EXCEPTION 'is_admin cannot be set by the account it belongs to'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NEW.role IS DISTINCT FROM OLD.role THEN
      RAISE EXCEPTION 'role must be changed via set_own_role(), which refuses admin'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NEW.metro_area_id IS DISTINCT FROM OLD.metro_area_id THEN
      RAISE EXCEPTION 'metro_area_id is derived from home location, not user-writable'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION enforce_user_profile_privileged_columns() IS
  'Blocks direct client writes to is_admin/role/metro_area_id. Backstop for the column-scoped GRANT in PART 7.';

DROP TRIGGER IF EXISTS trg_enforce_user_profile_privileged_columns ON user_profiles;
CREATE TRIGGER trg_enforce_user_profile_privileged_columns
  BEFORE UPDATE ON user_profiles
  FOR EACH ROW
  EXECUTE FUNCTION enforce_user_profile_privileged_columns();

-- ============================================================================
-- END FEATURE 063b: Role Persistence Through Signup
-- ============================================================================

-- ============================================================================
-- FEATURE 064: Employer Team Management
-- Three SECURITY DEFINER RPCs so employers can share company access with
-- accepted connections. Bypasses the SELECT-only RLS on employer_company_links.
-- Auto-upgrades the teammate to role='employer' on add (no demotion on remove).
-- ============================================================================

-- T001: get_team_members — returns the roster for a company the caller is linked to.
-- Needed because RLS on employer_company_links only exposes rows where
-- auth.uid() = user_id, so you can't see your teammates' rows directly.
CREATE OR REPLACE FUNCTION get_team_members(p_company_id UUID)
RETURNS TABLE(
  user_id UUID,
  display_name TEXT,
  avatar_url TEXT,
  joined_at TIMESTAMPTZ
)
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
BEGIN
  -- Caller must themselves be linked to this company
  IF NOT EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE employer_company_links.user_id = auth.uid()
      AND shared_company_id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Not linked to company';
  END IF;

  RETURN QUERY
  SELECT
    ecl.user_id,
    up.display_name,
    up.avatar_url,
    ecl.created_at AS joined_at
  FROM employer_company_links ecl
  JOIN user_profiles up ON up.id = ecl.user_id
  WHERE ecl.shared_company_id = p_company_id
  ORDER BY ecl.created_at ASC;
END;
$$;

GRANT EXECUTE ON FUNCTION get_team_members(UUID) TO authenticated;

COMMENT ON FUNCTION get_team_members(UUID) IS
  'Returns all users linked to the given company. Caller must be on the team. (Feature 064)';

-- T002: add_team_member — link a connection to a company and auto-upgrade their role.
CREATE OR REPLACE FUNCTION add_team_member(p_company_id UUID, p_user_id UUID)
RETURNS VOID
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
BEGIN
  -- Validation 1: caller must be linked to the company
  IF NOT EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE user_id = auth.uid() AND shared_company_id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Not linked to company';
  END IF;

  -- Validation 2: cannot add yourself
  IF p_user_id = auth.uid() THEN
    RAISE EXCEPTION 'Cannot add yourself';
  END IF;

  -- Validation 3: target must be in caller's accepted connections (bidirectional)
  IF NOT EXISTS (
    SELECT 1 FROM user_connections
    WHERE status = 'accepted'
      AND (
        (requester_id = auth.uid() AND addressee_id = p_user_id)
        OR
        (addressee_id = auth.uid() AND requester_id = p_user_id)
      )
  ) THEN
    RAISE EXCEPTION 'User is not in your connections';
  END IF;

  -- Insert link (idempotent — UNIQUE constraint makes ON CONFLICT fire on re-add)
  INSERT INTO employer_company_links (user_id, shared_company_id)
  VALUES (p_user_id, p_company_id)
  ON CONFLICT (user_id, shared_company_id) DO NOTHING;

  -- Auto-upgrade teammate to employer role so they see the right dashboard.
  -- Conditional on role='worker' — don't touch admins or existing employers.
  UPDATE user_profiles
  SET role = 'employer', updated_at = NOW()
  WHERE id = p_user_id AND role = 'worker';
END;
$$;

GRANT EXECUTE ON FUNCTION add_team_member(UUID, UUID) TO authenticated;

COMMENT ON FUNCTION add_team_member(UUID, UUID) IS
  'Grant a connected user access to a company you are linked to. Auto-upgrades their role to employer if currently worker. (Feature 064)';

-- T003: remove_team_member — revoke a user's link. No role demotion.
CREATE OR REPLACE FUNCTION remove_team_member(p_company_id UUID, p_user_id UUID)
RETURNS VOID
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
BEGIN
  -- Validation 1: caller must be linked to the company
  IF NOT EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE user_id = auth.uid() AND shared_company_id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Not linked to company';
  END IF;

  -- Validation 2: cannot remove yourself (prevents orphaning the company)
  IF p_user_id = auth.uid() THEN
    RAISE EXCEPTION 'Cannot remove yourself';
  END IF;

  DELETE FROM employer_company_links
  WHERE user_id = p_user_id AND shared_company_id = p_company_id;

  -- No role demotion — the removed user may still be on other companies' teams.
END;
$$;

GRANT EXECUTE ON FUNCTION remove_team_member(UUID, UUID) TO authenticated;

COMMENT ON FUNCTION remove_team_member(UUID, UUID) IS
  'Revoke a user''s access to a company you are linked to. Does not demote their role. (Feature 064)';

-- T004: hire_applicant — one-click hire from the application pipeline.
-- Atomically: mark application as hired, create accepted connection, add to team.
CREATE OR REPLACE FUNCTION hire_applicant(p_application_id UUID)
RETURNS VOID
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
DECLARE
  v_company_id UUID;
  v_applicant_id UUID;
  v_caller_id UUID := auth.uid();
BEGIN
  -- 1. Look up the application and verify it belongs to one of the caller's companies
  SELECT ja.shared_company_id, ja.user_id
  INTO v_company_id, v_applicant_id
  FROM job_applications ja
  WHERE ja.id = p_application_id;

  IF v_company_id IS NULL OR v_applicant_id IS NULL THEN
    RAISE EXCEPTION 'Application not found';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE user_id = v_caller_id AND shared_company_id = v_company_id
  ) THEN
    RAISE EXCEPTION 'Not linked to this company';
  END IF;

  -- 2. Cannot hire yourself
  IF v_applicant_id = v_caller_id THEN
    RAISE EXCEPTION 'Cannot hire yourself';
  END IF;

  -- 3. Update application outcome to 'hired' and status to 'closed'
  UPDATE job_applications
  SET outcome = 'hired', status = 'closed', updated_at = NOW()
  WHERE id = p_application_id;

  -- 4. Create accepted connection (skip if already exists)
  INSERT INTO user_connections (requester_id, addressee_id, status)
  VALUES (v_caller_id, v_applicant_id, 'accepted')
  ON CONFLICT (requester_id, addressee_id) DO UPDATE SET status = 'accepted';

  -- 5. Add applicant to the company team
  INSERT INTO employer_company_links (user_id, shared_company_id)
  VALUES (v_applicant_id, v_company_id)
  ON CONFLICT (user_id, shared_company_id) DO NOTHING;

  -- 6. Auto-upgrade worker role to employer
  UPDATE user_profiles
  SET role = 'employer', updated_at = NOW()
  WHERE id = v_applicant_id AND role = 'worker';
END;
$$;

GRANT EXECUTE ON FUNCTION hire_applicant(UUID) TO authenticated;

COMMENT ON FUNCTION hire_applicant(UUID) IS
  'One-click hire: mark application as hired, create accepted connection, add applicant to company team. (Feature 064)';

-- ============================================================================
-- END FEATURE 064: Employer Team Management
-- ============================================================================

-- ============================================================================
-- FEATURE 065: Employee Roster (team_members)
-- Lightweight employee roster for a company. Unlike the Feature 064 RPCs
-- (which manage registered-user access via employer_company_links), this table
-- tracks all employees including non-registered people (name/email entries).
-- ============================================================================

CREATE TABLE IF NOT EXISTS team_members (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id UUID NOT NULL REFERENCES shared_companies(id) ON DELETE CASCADE,
  user_id UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  name TEXT NOT NULL,
  email TEXT NOT NULL,
  role_title TEXT,
  start_date DATE,
  added_by UUID NOT NULL REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_team_members_company ON team_members(company_id);
CREATE INDEX IF NOT EXISTS idx_team_members_email ON team_members(company_id, email);

ALTER TABLE team_members ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "team_members_employer_read" ON team_members;
CREATE POLICY "team_members_employer_read" ON team_members
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM employer_company_links
      WHERE employer_company_links.user_id = auth.uid()
        AND employer_company_links.shared_company_id = team_members.company_id
    )
  );

DROP POLICY IF EXISTS "team_members_employer_insert" ON team_members;
CREATE POLICY "team_members_employer_insert" ON team_members
  FOR INSERT WITH CHECK (added_by = auth.uid() AND EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE employer_company_links.user_id = auth.uid()
      AND employer_company_links.shared_company_id = team_members.company_id
  ));

DROP POLICY IF EXISTS "team_members_employer_update" ON team_members;
CREATE POLICY "team_members_employer_update" ON team_members
  FOR UPDATE USING (EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE employer_company_links.user_id = auth.uid()
      AND employer_company_links.shared_company_id = team_members.company_id
  ));

DROP POLICY IF EXISTS "team_members_employer_delete" ON team_members;
CREATE POLICY "team_members_employer_delete" ON team_members
  FOR DELETE USING (EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE employer_company_links.user_id = auth.uid()
      AND employer_company_links.shared_company_id = team_members.company_id
  ));

DROP TRIGGER IF EXISTS set_team_members_updated_at ON team_members;
CREATE TRIGGER set_team_members_updated_at
  BEFORE UPDATE ON team_members
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

-- Note: supabase_realtime publication is managed by Supabase.
-- ALTER PUBLICATION supabase_realtime ADD TABLE team_members;

-- ============================================================================
-- END FEATURE 065: Employee Roster (team_members)
-- ============================================================================

-- ============================================================================
-- FEATURE 066: Workforce Scheduling (team_shifts)
-- Weekly shift scheduling for team members. Employer assigns shift blocks
-- to team members for a given company. Supports shift types (regular, on-call,
-- interview, training, meeting) and optional notes.
-- ============================================================================

-- Business hours columns on shared_companies
ALTER TABLE shared_companies ADD COLUMN IF NOT EXISTS business_open_time TIME DEFAULT '08:00';
ALTER TABLE shared_companies ADD COLUMN IF NOT EXISTS business_close_time TIME DEFAULT '18:00';

CREATE TABLE IF NOT EXISTS team_shifts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id UUID NOT NULL REFERENCES shared_companies(id) ON DELETE CASCADE,
  user_id UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  shift_date DATE NOT NULL,
  start_time TIME NOT NULL,
  end_time TIME NOT NULL,
  shift_type TEXT NOT NULL DEFAULT 'regular'
    CHECK (shift_type IN ('regular', 'on_call', 'interview', 'training', 'meeting')),
  notes TEXT,
  created_by UUID NOT NULL REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  -- Overnight shifts (e.g. 22:00→02:00) are valid; only zero-length is forbidden.
  -- Downstream RPCs add INTERVAL '1 day' / +1 to shift_date when end_time < start_time.
  CONSTRAINT no_zero_duration CHECK (end_time <> start_time)
);

CREATE INDEX IF NOT EXISTS idx_team_shifts_company_date
  ON team_shifts(company_id, shift_date);
CREATE INDEX IF NOT EXISTS idx_team_shifts_user_date
  ON team_shifts(user_id, shift_date);

ALTER TABLE team_shifts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "team_shifts_employer_read" ON team_shifts;
CREATE POLICY "team_shifts_employer_read" ON team_shifts
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM employer_company_links
      WHERE employer_company_links.user_id = auth.uid()
        AND employer_company_links.shared_company_id = team_shifts.company_id
    )
  );

DROP POLICY IF EXISTS "team_shifts_employer_insert" ON team_shifts;
CREATE POLICY "team_shifts_employer_insert" ON team_shifts
  FOR INSERT WITH CHECK (created_by = auth.uid() AND EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE employer_company_links.user_id = auth.uid()
      AND employer_company_links.shared_company_id = team_shifts.company_id
  ));

DROP POLICY IF EXISTS "team_shifts_employer_update" ON team_shifts;
CREATE POLICY "team_shifts_employer_update" ON team_shifts
  FOR UPDATE USING (EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE employer_company_links.user_id = auth.uid()
      AND employer_company_links.shared_company_id = team_shifts.company_id
  ));

DROP POLICY IF EXISTS "team_shifts_employer_delete" ON team_shifts;
CREATE POLICY "team_shifts_employer_delete" ON team_shifts
  FOR DELETE USING (EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE employer_company_links.user_id = auth.uid()
      AND employer_company_links.shared_company_id = team_shifts.company_id
  ));

DROP TRIGGER IF EXISTS set_team_shifts_updated_at ON team_shifts;
CREATE TRIGGER set_team_shifts_updated_at
  BEFORE UPDATE ON team_shifts
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

-- S001: get_team_shifts — returns shifts for a date range with joined profile
CREATE OR REPLACE FUNCTION get_team_shifts(
  p_company_id UUID,
  p_start_date DATE,
  p_end_date DATE
)
RETURNS TABLE(
  id UUID,
  company_id UUID,
  user_id UUID,
  display_name TEXT,
  avatar_url TEXT,
  shift_date DATE,
  start_time TIME,
  end_time TIME,
  shift_type TEXT,
  notes TEXT,
  created_by UUID,
  created_at TIMESTAMPTZ,
  updated_at TIMESTAMPTZ
)
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE employer_company_links.user_id = auth.uid()
      AND shared_company_id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Not linked to company';
  END IF;

  RETURN QUERY
  SELECT
    ts.id,
    ts.company_id,
    ts.user_id,
    up.display_name,
    up.avatar_url,
    ts.shift_date,
    ts.start_time,
    ts.end_time,
    ts.shift_type,
    ts.notes,
    ts.created_by,
    ts.created_at,
    ts.updated_at
  FROM team_shifts ts
  LEFT JOIN user_profiles up ON up.id = ts.user_id
  WHERE ts.company_id = p_company_id
    AND ts.shift_date >= p_start_date
    AND ts.shift_date <= p_end_date
  ORDER BY ts.shift_date ASC, ts.start_time ASC;
END;
$$;

GRANT EXECUTE ON FUNCTION get_team_shifts(UUID, DATE, DATE) TO authenticated;

-- S002: upsert_shift — create or update a shift
CREATE OR REPLACE FUNCTION upsert_shift(
  p_company_id UUID,
  p_shift_id UUID,
  p_user_id UUID,
  p_shift_date DATE,
  p_start_time TIME,
  p_end_time TIME,
  p_shift_type TEXT DEFAULT 'regular',
  p_notes TEXT DEFAULT NULL
)
RETURNS UUID
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
DECLARE
  v_id UUID;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE employer_company_links.user_id = auth.uid()
      AND shared_company_id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Not linked to company';
  END IF;

  IF p_end_time <= p_start_time THEN
    RAISE EXCEPTION 'End time must be after start time';
  END IF;

  IF p_shift_id IS NULL THEN
    INSERT INTO team_shifts (company_id, user_id, shift_date, start_time, end_time, shift_type, notes, created_by)
    VALUES (p_company_id, p_user_id, p_shift_date, p_start_time, p_end_time, p_shift_type, p_notes, auth.uid())
    RETURNING team_shifts.id INTO v_id;
  ELSE
    UPDATE team_shifts
    SET user_id = p_user_id,
        shift_date = p_shift_date,
        start_time = p_start_time,
        end_time = p_end_time,
        shift_type = p_shift_type,
        notes = p_notes,
        updated_at = NOW()
    WHERE team_shifts.id = p_shift_id AND team_shifts.company_id = p_company_id
    RETURNING team_shifts.id INTO v_id;

    IF v_id IS NULL THEN
      RAISE EXCEPTION 'Shift not found or not in this company';
    END IF;
  END IF;

  RETURN v_id;
END;
$$;

GRANT EXECUTE ON FUNCTION upsert_shift(UUID, UUID, UUID, DATE, TIME, TIME, TEXT, TEXT) TO authenticated;

-- S003: delete_shift — remove a shift
CREATE OR REPLACE FUNCTION delete_shift(p_company_id UUID, p_shift_id UUID)
RETURNS VOID
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE employer_company_links.user_id = auth.uid()
      AND shared_company_id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Not linked to company';
  END IF;

  DELETE FROM team_shifts WHERE team_shifts.id = p_shift_id AND team_shifts.company_id = p_company_id;
END;
$$;

GRANT EXECUTE ON FUNCTION delete_shift(UUID, UUID) TO authenticated;

-- S004: update_business_hours — update company open/close times
CREATE OR REPLACE FUNCTION update_business_hours(
  p_company_id UUID,
  p_open_time TIME,
  p_close_time TIME
)
RETURNS VOID
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
BEGIN
  -- Auth: caller must be linked to the company
  IF NOT EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE shared_company_id = p_company_id AND user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'Not authorized for this company';
  END IF;

  -- Validate close > open
  IF p_close_time <= p_open_time THEN
    RAISE EXCEPTION 'Close time must be after open time';
  END IF;

  UPDATE shared_companies
  SET business_open_time = p_open_time,
      business_close_time = p_close_time
  WHERE id = p_company_id;
END;
$$;

GRANT EXECUTE ON FUNCTION update_business_hours(UUID, TIME, TIME) TO authenticated;

-- S005: copy_week_shifts — duplicate shifts from one week to another
CREATE OR REPLACE FUNCTION copy_week_shifts(
  p_company_id UUID,
  p_source_start DATE,
  p_target_start DATE
)
RETURNS INT
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
DECLARE
  v_offset INT;
  v_count INT;
BEGIN
  -- Auth: caller must be linked to the company
  IF NOT EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE shared_company_id = p_company_id AND user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'Not authorized for this company';
  END IF;

  -- Calculate day offset between source and target weeks
  v_offset := p_target_start - p_source_start;

  IF v_offset = 0 THEN
    RAISE EXCEPTION 'Source and target weeks must be different';
  END IF;

  -- Copy shifts with date offset (additive — does not remove existing target shifts)
  INSERT INTO team_shifts (company_id, user_id, shift_date, start_time, end_time, shift_type, notes, created_by)
  SELECT
    company_id,
    user_id,
    shift_date + v_offset,
    start_time,
    end_time,
    shift_type,
    notes,
    auth.uid()
  FROM team_shifts
  WHERE company_id = p_company_id
    AND shift_date >= p_source_start
    AND shift_date <= p_source_start + 6;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

GRANT EXECUTE ON FUNCTION copy_week_shifts(UUID, DATE, DATE) TO authenticated;

-- S006: batch_create_shifts — create multiple shifts in one call (for weekly patterns)
CREATE OR REPLACE FUNCTION batch_create_shifts(
  p_company_id UUID,
  p_user_id UUID,
  p_entries JSONB
)
RETURNS INT
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
DECLARE
  v_min_date DATE;
  v_max_date DATE;
  v_count INT;
BEGIN
  -- Auth: caller must be linked to the company
  IF NOT EXISTS (
    SELECT 1 FROM employer_company_links
    WHERE shared_company_id = p_company_id AND user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'Not authorized for this company';
  END IF;

  -- Find date range covered by entries
  SELECT MIN((e->>'shift_date')::DATE), MAX((e->>'shift_date')::DATE)
  INTO v_min_date, v_max_date
  FROM jsonb_array_elements(p_entries) AS e;

  -- Delete existing shifts for this user in the date range (clean replace)
  DELETE FROM team_shifts
  WHERE company_id = p_company_id
    AND user_id IS NOT DISTINCT FROM p_user_id
    AND shift_date >= v_min_date
    AND shift_date <= v_max_date;

  -- Insert all entries
  INSERT INTO team_shifts (company_id, user_id, shift_date, start_time, end_time, shift_type, notes, created_by)
  SELECT
    p_company_id,
    p_user_id,
    (e->>'shift_date')::DATE,
    (e->>'start_time')::TIME,
    (e->>'end_time')::TIME,
    COALESCE(e->>'shift_type', 'regular'),
    e->>'notes',
    auth.uid()
  FROM jsonb_array_elements(p_entries) AS e;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

GRANT EXECUTE ON FUNCTION batch_create_shifts(UUID, UUID, JSONB) TO authenticated;

-- ============================================================================
-- END FEATURE 066: Workforce Scheduling (team_shifts)
-- ============================================================================

-- ============================================================================
-- FEATURE 067: Worker Schedule View + Time Tracking
--
-- Workers see shifts assigned to them across ALL companies in one view (the
-- employer grid is single-company). Workers clock in/out of shifts; entries
-- store the client-stamped instant (offline-first) plus server receipt time.
--
-- Timezone source: metro_areas.timezone. A shift's wall-clock time
-- (shift_date + start_time) is interpreted in the company's metro zone via
-- Postgres AT TIME ZONE. The RPCs precompute timestamptz boundaries so the
-- client compares against Date.now() with no tz library.
--
-- Validation:
--   - Clock-in opens 15 min before shift start (no late cutoff).
--   - One open time_entry per user, enforced by partial unique index. The RPC
--     checks first to give a clean error; the index catches races.
--   - Forgotten clock-outs auto-close at shift_end + 1 hr, lazily — both
--     get_worker_shifts and clock_in sweep stale entries before proceeding.
-- ============================================================================

-- W001: Metro timezone — IANA tz string. Companies inherit via metro_area_id.
ALTER TABLE metro_areas
  ADD COLUMN IF NOT EXISTS timezone TEXT NOT NULL DEFAULT 'America/New_York';

-- W002: Worker can read shifts assigned to them. Additive — RLS policies are
-- OR'd, so the existing employer_read policy continues to work unchanged.
DROP POLICY IF EXISTS team_shifts_worker_read_own ON team_shifts;
CREATE POLICY team_shifts_worker_read_own ON team_shifts
  FOR SELECT
  USING (user_id = auth.uid());

-- W003: time_entries — clock-in/out records.
CREATE TABLE IF NOT EXISTS time_entries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  -- Idempotency key. Client generates crypto.randomUUID() per clock-in event,
  -- queues to IndexedDB, retries on flaky network. Replays hit the unique
  -- constraint and the RPC returns the existing row instead of erroring.
  client_event_id UUID NOT NULL,
  shift_id UUID NOT NULL REFERENCES team_shifts(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  -- Client-stamped instant (Date.now() at button press). Authoritative for
  -- "when did the worker actually clock in" since sync may be minutes later.
  clock_in_at TIMESTAMPTZ NOT NULL,
  -- Server receipt. clock_in_synced_at − clock_in_at = offline gap.
  clock_in_synced_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  clock_out_at TIMESTAMPTZ,
  clock_out_synced_at TIMESTAMPTZ,
  status TEXT NOT NULL DEFAULT 'confirmed'
    CHECK (status IN ('confirmed', 'auto_closed')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT time_entries_client_event_unique UNIQUE (user_id, client_event_id),
  CONSTRAINT time_entries_clock_out_after_in
    CHECK (clock_out_at IS NULL OR clock_out_at >= clock_in_at)
);

CREATE INDEX IF NOT EXISTS idx_time_entries_shift ON time_entries(shift_id);
CREATE INDEX IF NOT EXISTS idx_time_entries_user_open
  ON time_entries(user_id) WHERE clock_out_at IS NULL;

-- W004: One open entry per worker. The clock_in RPC checks this for a
-- friendly error, but offline-first means two devices could sync at once —
-- this index is the real guarantee.
CREATE UNIQUE INDEX IF NOT EXISTS uniq_time_entries_one_open_per_user
  ON time_entries(user_id) WHERE clock_out_at IS NULL;

-- W005: RLS on time_entries.
ALTER TABLE time_entries ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS time_entries_worker_read_own ON time_entries;
CREATE POLICY time_entries_worker_read_own ON time_entries
  FOR SELECT
  USING (user_id = auth.uid());

-- Worker can correct an auto_closed clock_out_at within 24 h. Cannot reopen
-- (clock_out_at NOT NULL gate), cannot touch confirmed entries (those came
-- from clock_out RPC and represent a deliberate button press).
DROP POLICY IF EXISTS time_entries_worker_correct_auto_closed ON time_entries;
CREATE POLICY time_entries_worker_correct_auto_closed ON time_entries
  FOR UPDATE
  USING (
    user_id = auth.uid()
    AND status = 'auto_closed'
    AND clock_in_at > NOW() - INTERVAL '24 hours'
  )
  WITH CHECK (
    user_id = auth.uid()
    AND status = 'auto_closed'
    AND clock_out_at IS NOT NULL
  );

DROP POLICY IF EXISTS time_entries_employer_read ON time_entries;
CREATE POLICY time_entries_employer_read ON time_entries
  FOR SELECT
  USING (
    EXISTS (
      SELECT 1
      FROM team_shifts ts
      JOIN employer_company_links ecl ON ecl.shared_company_id = ts.company_id
      WHERE ts.id = time_entries.shift_id
        AND ecl.user_id = auth.uid()
    )
  );

-- W006: Lazy stale-entry sweep. Closes any of the user's entries that are
-- still open more than 1 h past the shift's scheduled end. clock_out_at is
-- set to the scheduled end (not NOW()) so the worker doesn't get paid for
-- the gap. Returns the count for the caller to surface a banner.
CREATE OR REPLACE FUNCTION close_stale_time_entries(p_user_id UUID)
RETURNS INT
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
DECLARE
  v_count INT;
BEGIN
  WITH stale AS (
    SELECT
      te.id,
      -- Overnight shift: end_time < start_time means the shift ends on the
      -- next calendar day. (false::int = 0, true::int = 1)
      (ts.shift_date + (ts.end_time < ts.start_time)::int + ts.end_time)
        AT TIME ZONE ma.timezone AS shift_end_at
    FROM time_entries te
    JOIN team_shifts ts ON ts.id = te.shift_id
    JOIN shared_companies sc ON sc.id = ts.company_id
    JOIN metro_areas ma ON ma.id = sc.metro_area_id
    WHERE te.user_id = p_user_id
      AND te.clock_out_at IS NULL
      AND NOW() > (ts.shift_date + (ts.end_time < ts.start_time)::int + ts.end_time + INTERVAL '1 hour')
                  AT TIME ZONE ma.timezone
  )
  UPDATE time_entries te
  SET
    clock_out_at = stale.shift_end_at,
    clock_out_synced_at = NOW(),
    status = 'auto_closed',
    updated_at = NOW()
  FROM stale
  WHERE te.id = stale.id;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- W007: get_worker_shifts — cross-company schedule for the current user.
-- Precomputes clock_in_opens_at/shift_end_at as timestamptz so the client
-- compares against Date.now() with no tz library. Joins company name for
-- display and joins active time_entry so the UI knows whether to show
-- "Clock In" vs "Clock Out". Sweeps stale entries first so the worker
-- never sees yesterday's shift as still open.
CREATE OR REPLACE FUNCTION get_worker_shifts(
  p_start_date DATE,
  p_end_date DATE
)
RETURNS TABLE(
  id UUID,
  company_id UUID,
  company_name VARCHAR(255),
  shift_date DATE,
  start_time TIME,
  end_time TIME,
  shift_type TEXT,
  notes TEXT,
  metro_timezone TEXT,
  clock_in_opens_at TIMESTAMPTZ,
  shift_end_at TIMESTAMPTZ,
  active_entry_id UUID,
  active_clock_in_at TIMESTAMPTZ,
  active_entry_status TEXT
)
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
BEGIN
  PERFORM close_stale_time_entries(auth.uid());

  RETURN QUERY
  SELECT
    ts.id,
    ts.company_id,
    sc.name,
    ts.shift_date,
    ts.start_time,
    ts.end_time,
    ts.shift_type,
    ts.notes,
    ma.timezone,
    (ts.shift_date + ts.start_time - INTERVAL '15 minutes') AT TIME ZONE ma.timezone,
    -- Overnight shift end falls on the next day:
    (ts.shift_date + (ts.end_time < ts.start_time)::int + ts.end_time) AT TIME ZONE ma.timezone,
    te.id,
    te.clock_in_at,
    te.status
  FROM team_shifts ts
  JOIN shared_companies sc ON sc.id = ts.company_id
  JOIN metro_areas ma ON ma.id = sc.metro_area_id
  LEFT JOIN time_entries te ON te.shift_id = ts.id
    AND te.user_id = auth.uid()
    AND te.clock_out_at IS NULL
  WHERE ts.user_id = auth.uid()
    AND ts.shift_date >= p_start_date
    AND ts.shift_date <= p_end_date
  ORDER BY ts.shift_date ASC, ts.start_time ASC;
END;
$$;

GRANT EXECUTE ON FUNCTION get_worker_shifts(DATE, DATE) TO authenticated;

-- W008: clock_in — validate window + open-entry, then insert.
-- Idempotent on (user_id, client_event_id): a replay returns the existing
-- row. Client timestamp is informational; validation uses NOW() so the
-- client clock can't be skewed to defeat the early window.
CREATE OR REPLACE FUNCTION clock_in(
  p_client_event_id UUID,
  p_shift_id UUID,
  p_client_timestamp TIMESTAMPTZ
)
RETURNS time_entries
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_existing time_entries;
  v_opens_at TIMESTAMPTZ;
  v_open_company TEXT;
  v_result time_entries;
BEGIN
  -- Idempotency: replay of a synced event returns the existing row.
  SELECT * INTO v_existing FROM time_entries
  WHERE user_id = v_uid AND client_event_id = p_client_event_id;
  IF FOUND THEN
    RETURN v_existing;
  END IF;

  PERFORM close_stale_time_entries(v_uid);

  -- Compute the clock-in window from shift + metro tz, and confirm
  -- this user is the assigned worker.
  SELECT (ts.shift_date + ts.start_time - INTERVAL '15 minutes') AT TIME ZONE ma.timezone
  INTO v_opens_at
  FROM team_shifts ts
  JOIN shared_companies sc ON sc.id = ts.company_id
  JOIN metro_areas ma ON ma.id = sc.metro_area_id
  WHERE ts.id = p_shift_id AND ts.user_id = v_uid;

  IF v_opens_at IS NULL THEN
    RAISE EXCEPTION 'Shift not found or not assigned to you'
      USING ERRCODE = 'P0001';
  END IF;

  IF NOW() < v_opens_at THEN
    RAISE EXCEPTION 'Too early — clock-in opens at %', v_opens_at
      USING ERRCODE = 'P0001', HINT = 'early_window';
  END IF;

  -- Open-entry check (the partial unique index would catch a race, but
  -- this gives a useful error naming the conflicting company).
  SELECT sc.name INTO v_open_company
  FROM time_entries te
  JOIN team_shifts ts ON ts.id = te.shift_id
  JOIN shared_companies sc ON sc.id = ts.company_id
  WHERE te.user_id = v_uid AND te.clock_out_at IS NULL;

  IF v_open_company IS NOT NULL THEN
    RAISE EXCEPTION 'Already clocked in at %', v_open_company
      USING ERRCODE = 'P0001', HINT = 'open_entry';
  END IF;

  INSERT INTO time_entries (client_event_id, shift_id, user_id, clock_in_at)
  VALUES (p_client_event_id, p_shift_id, v_uid, p_client_timestamp)
  RETURNING * INTO v_result;

  RETURN v_result;
END;
$$;

GRANT EXECUTE ON FUNCTION clock_in(UUID, UUID, TIMESTAMPTZ) TO authenticated;

-- W009: clock_out — close an open entry.
CREATE OR REPLACE FUNCTION clock_out(
  p_time_entry_id UUID,
  p_client_timestamp TIMESTAMPTZ
)
RETURNS time_entries
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
DECLARE
  v_result time_entries;
BEGIN
  UPDATE time_entries
  SET
    clock_out_at = GREATEST(p_client_timestamp, clock_in_at),
    clock_out_synced_at = NOW(),
    updated_at = NOW()
  WHERE id = p_time_entry_id
    AND user_id = auth.uid()
    AND clock_out_at IS NULL
  RETURNING * INTO v_result;

  IF v_result.id IS NULL THEN
    RAISE EXCEPTION 'Time entry not found, not yours, or already closed'
      USING ERRCODE = 'P0001';
  END IF;

  RETURN v_result;
END;
$$;

GRANT EXECUTE ON FUNCTION clock_out(UUID, TIMESTAMPTZ) TO authenticated;

-- W010: get_worker_week_summary — scheduled vs worked hours, server-side.
--
-- "Scheduled" sums (end_time - start_time) over the worker's shifts in range.
-- "Worked" sums (clock_out_at - clock_in_at) over time_entries for the SAME
-- shifts — joining through shift_id keeps the two figures comparable. Open
-- entries contribute live via COALESCE(clock_out_at, NOW()) so the number
-- ticks while you're on the clock.
--
-- Sweeps stale entries first, same as get_worker_shifts. Without that, a
-- forgotten clock-out from yesterday would balloon worked_hours through the
-- NOW() branch until something else closed it.
--
-- timestamptz subtraction is absolute (epoch difference), so no AT TIME ZONE
-- gymnastics needed on the worked side. The scheduled side is naive TIME
-- arithmetic, also tz-free — interval is interval.
CREATE OR REPLACE FUNCTION get_worker_week_summary(
  p_start_date DATE,
  p_end_date DATE
)
RETURNS TABLE (
  scheduled_hours NUMERIC,
  worked_hours NUMERIC
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
BEGIN
  PERFORM close_stale_time_entries(v_uid);

  RETURN QUERY
  WITH my_shifts AS (
    SELECT ts.id, ts.start_time, ts.end_time
    FROM team_shifts ts
    WHERE ts.user_id = v_uid
      AND ts.shift_date BETWEEN p_start_date AND p_end_date
  ),
  scheduled AS (
    -- TIME subtraction goes negative across midnight (02:00 - 22:00 = -20h).
    -- Adding 24h when end < start gives the true wrap-around duration.
    SELECT COALESCE(
      SUM(EXTRACT(EPOCH FROM (
        s.end_time - s.start_time
        + CASE WHEN s.end_time < s.start_time THEN INTERVAL '24 hours' ELSE INTERVAL '0' END
      )) / 3600.0), 0
    ) AS hrs
    FROM my_shifts s
  ),
  worked AS (
    SELECT COALESCE(
      SUM(
        EXTRACT(EPOCH FROM (COALESCE(te.clock_out_at, NOW()) - te.clock_in_at))
        / 3600.0
      ), 0
    ) AS hrs
    FROM time_entries te
    JOIN my_shifts s ON s.id = te.shift_id
    WHERE te.user_id = v_uid
  )
  SELECT
    ROUND(scheduled.hrs::NUMERIC, 2),
    ROUND(worked.hrs::NUMERIC, 2)
  FROM scheduled, worked;
END;
$$;

GRANT EXECUTE ON FUNCTION get_worker_week_summary(DATE, DATE) TO authenticated;

-- ============================================================================
-- END FEATURE 067: Worker Schedule View + Time Tracking
-- ============================================================================

-- ============================================================================
-- FEATURE: Admin User List (SECURITY DEFINER function)
-- ============================================================================

-- Admin-only function that joins user_profiles with auth.users.
-- SECURITY DEFINER runs as the function creator (postgres), which CAN read
-- auth.users. The admin check inside the function is the access policy —
-- non-admins get a raised exception, never the data.
-- This does NOT modify any existing RLS policies on user_profiles.
-- The return type gained company_names (the admin Users table reads it), and
-- CREATE OR REPLACE cannot change a return type, so drop first. Re-runnable.
DROP FUNCTION IF EXISTS admin_list_users();
CREATE OR REPLACE FUNCTION admin_list_users()
RETURNS TABLE (
  id UUID,
  email TEXT,
  display_name TEXT,
  username TEXT,
  role TEXT,
  is_admin BOOLEAN,
  created_at TIMESTAMPTZ,
  last_sign_in_at TIMESTAMPTZ,
  company_names TEXT[]
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM user_profiles up WHERE up.id = auth.uid() AND up.is_admin = true
  ) THEN
    RAISE EXCEPTION 'Admin access required';
  END IF;

  RETURN QUERY
  SELECT
    up.id,
    au.email::TEXT,
    up.display_name,
    up.username,
    up.role,
    up.is_admin,
    up.created_at,
    au.last_sign_in_at,
    COALESCE(
      (SELECT array_agg(sc.name::TEXT ORDER BY sc.name)
         FROM employer_company_links ecl
         JOIN shared_companies sc ON sc.id = ecl.shared_company_id
        WHERE ecl.user_id = up.id),
      ARRAY[]::TEXT[]
    )
  FROM user_profiles up
  JOIN auth.users au ON au.id = up.id
  ORDER BY up.created_at DESC;
END;
$$;

GRANT EXECUTE ON FUNCTION admin_list_users() TO authenticated;

-- ============================================================================
-- END FEATURE: Admin User List
-- ============================================================================

-- ═══════════════════════════════════════════════════════════════════════════
-- INDUSTRY TAXONOMY (2026-03-22) — hierarchical categorization for companies
-- Source: Model B sandbox (TASK_15112), best-of-both merge
-- ═══════════════════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS industries (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  parent_id   UUID REFERENCES industries(id) ON DELETE RESTRICT,
  slug        VARCHAR(64) NOT NULL UNIQUE,
  name        VARCHAR(100) NOT NULL,
  icon        VARCHAR(32),
  color       VARCHAR(16),
  sort_order  INTEGER NOT NULL DEFAULT 0,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_industries_parent ON industries(parent_id);

COMMENT ON TABLE industries IS 'Hierarchical industry taxonomy. Adjacency list; query via get_industry_descendants().';
COMMENT ON COLUMN industries.color IS 'DaisyUI semantic token name (primary|secondary|accent|info|success|warning|error). Null inherits from parent.';
COMMENT ON COLUMN industries.icon IS 'lucide-react icon name. Null inherits from parent.';

ALTER TABLE industries ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Anyone can view industries" ON industries;
CREATE POLICY "Anyone can view industries" ON industries
  FOR SELECT USING (true);

DROP POLICY IF EXISTS "Admin can insert industries" ON industries;
CREATE POLICY "Admin can insert industries" ON industries
  FOR INSERT WITH CHECK (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Admin can update industries" ON industries;
CREATE POLICY "Admin can update industries" ON industries
  FOR UPDATE USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Admin can delete industries" ON industries;
CREATE POLICY "Admin can delete industries" ON industries
  FOR DELETE USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

GRANT SELECT ON industries TO anon;
GRANT SELECT ON industries TO authenticated;

-- company_industries: polymorphic junction (shared XOR private)
CREATE TABLE IF NOT EXISTS company_industries (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  shared_company_id   UUID REFERENCES shared_companies(id) ON DELETE CASCADE,
  private_company_id  UUID REFERENCES private_companies(id) ON DELETE CASCADE,
  industry_id         UUID NOT NULL REFERENCES industries(id) ON DELETE CASCADE,
  is_primary          BOOLEAN NOT NULL DEFAULT FALSE,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT company_industries_xor CHECK (
    (shared_company_id IS NOT NULL)::int + (private_company_id IS NOT NULL)::int = 1
  )
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_company_industries_shared
  ON company_industries(shared_company_id, industry_id) WHERE shared_company_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS uq_company_industries_private
  ON company_industries(private_company_id, industry_id) WHERE private_company_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS uq_company_industries_shared_primary
  ON company_industries(shared_company_id) WHERE shared_company_id IS NOT NULL AND is_primary;
CREATE UNIQUE INDEX IF NOT EXISTS uq_company_industries_private_primary
  ON company_industries(private_company_id) WHERE private_company_id IS NOT NULL AND is_primary;
CREATE INDEX IF NOT EXISTS idx_company_industries_industry ON company_industries(industry_id);

COMMENT ON TABLE company_industries IS 'Polymorphic M:N. XOR: exactly one of shared_company_id/private_company_id. Partial unique indexes enforce (company,industry) pairs and at-most-one-primary-per-company.';

ALTER TABLE company_industries ENABLE ROW LEVEL SECURITY;

-- Split policies: Postgres ORs multiple SELECT policies.
-- Shared-linked rows are world-readable (matches shared_companies RLS).
DROP POLICY IF EXISTS "Anyone views shared company industries" ON company_industries;
CREATE POLICY "Anyone views shared company industries" ON company_industries
  FOR SELECT USING (shared_company_id IS NOT NULL);

-- Private-linked rows visible only to owner.
DROP POLICY IF EXISTS "Owner views private company industries" ON company_industries;
CREATE POLICY "Owner views private company industries" ON company_industries
  FOR SELECT USING (
    private_company_id IN (SELECT id FROM private_companies WHERE user_id = auth.uid())
  );

-- Writes: admin for shared-linked, owner for private-linked.
DROP POLICY IF EXISTS "Admin manages shared company industries" ON company_industries;
CREATE POLICY "Admin manages shared company industries" ON company_industries
  FOR ALL USING (
    shared_company_id IS NOT NULL
    AND EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  ) WITH CHECK (
    shared_company_id IS NOT NULL
    AND EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Owner manages private company industries" ON company_industries;
CREATE POLICY "Owner manages private company industries" ON company_industries
  FOR ALL USING (
    private_company_id IN (SELECT id FROM private_companies WHERE user_id = auth.uid())
  ) WITH CHECK (
    private_company_id IN (SELECT id FROM private_companies WHERE user_id = auth.uid())
  );

GRANT SELECT ON company_industries TO anon;
GRANT SELECT ON company_industries TO authenticated;

-- industry_suggestions: user-proposed taxonomy additions, admin-moderated
CREATE TABLE IF NOT EXISTS industry_suggestions (
  id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id               UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  suggested_name        VARCHAR(100) NOT NULL,
  suggested_parent_id   UUID REFERENCES industries(id) ON DELETE SET NULL,
  rationale             TEXT,
  status                VARCHAR(16) NOT NULL DEFAULT 'pending'
                          CHECK (status IN ('pending','approved','rejected','merged')),
  resolved_industry_id  UUID REFERENCES industries(id) ON DELETE SET NULL,
  admin_notes           TEXT,
  created_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  resolved_at           TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_industry_suggestions_status
  ON industry_suggestions(status) WHERE status = 'pending';

ALTER TABLE industry_suggestions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users view own suggestions" ON industry_suggestions;
CREATE POLICY "Users view own suggestions" ON industry_suggestions
  FOR SELECT USING (user_id = auth.uid());

DROP POLICY IF EXISTS "Admin views all suggestions" ON industry_suggestions;
CREATE POLICY "Admin views all suggestions" ON industry_suggestions
  FOR SELECT USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Users create suggestions" ON industry_suggestions;
CREATE POLICY "Users create suggestions" ON industry_suggestions
  FOR INSERT WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "Admin resolves suggestions" ON industry_suggestions;
CREATE POLICY "Admin resolves suggestions" ON industry_suggestions
  FOR UPDATE USING (
    EXISTS (SELECT 1 FROM user_profiles WHERE id = auth.uid() AND is_admin = true)
  );

DROP POLICY IF EXISTS "Users delete own pending suggestions" ON industry_suggestions;
CREATE POLICY "Users delete own pending suggestions" ON industry_suggestions
  FOR DELETE USING (user_id = auth.uid() AND status = 'pending');

-- Recursive descendant expansion. PostgREST can't ship CTEs; wrap in function.
CREATE OR REPLACE FUNCTION get_industry_descendants(root_ids UUID[])
RETURNS TABLE(industry_id UUID)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public
AS $$
  WITH RECURSIVE tree AS (
    SELECT id FROM industries WHERE id = ANY(root_ids)
    -- UNION (not UNION ALL): deduplication is the cycle-termination
    -- condition. If an admin writes a parent_id cycle, the recursion
    -- reaches fixpoint (no new rows) and halts instead of spinning.
    UNION
    SELECT i.id FROM industries i JOIN tree t ON i.parent_id = t.id
  )
  SELECT id FROM tree;
$$;

COMMENT ON FUNCTION get_industry_descendants IS 'Returns root_ids plus all transitive children. Recursive CTE wrapped for PostgREST.';

-- Filter helper: expand industry roots -> company IDs (both polymorphs).
-- SECURITY INVOKER means RLS on company_industries does ALL row gating.
DROP FUNCTION IF EXISTS filter_companies_by_industry(UUID[], UUID);
CREATE OR REPLACE FUNCTION filter_companies_by_industry(root_industry_ids UUID[])
RETURNS TABLE(shared_company_id UUID, private_company_id UUID)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public
AS $$
  SELECT DISTINCT ci.shared_company_id, ci.private_company_id
  FROM company_industries ci
  WHERE ci.industry_id IN (SELECT industry_id FROM get_industry_descendants(root_industry_ids));
$$;

COMMENT ON FUNCTION filter_companies_by_industry IS 'Two-round-trip filter: call this RPC, then .or() the returned IDs against user_companies_unified.';

-- Seed taxonomy. Stable UUIDs so children can reference parents by literal.
-- Re-runs are no-ops via ON CONFLICT (slug) DO NOTHING.
-- Color values are DaisyUI token names matching keyof ThemeColors (useThemeColors.ts:25-33).

-- Roots (level 1)
INSERT INTO industries (id, parent_id, slug, name, icon, color, sort_order) VALUES
  ('10000000-0000-4000-a000-000000000001', NULL, 'transportation', 'Transportation', 'truck', 'info', 1),
  ('10000000-0000-4000-a000-000000000002', NULL, 'food-and-hospitality', 'Food & Hospitality', 'utensils', 'warning', 2),
  ('10000000-0000-4000-a000-000000000003', NULL, 'retail', 'Retail', 'shopping-bag', 'accent', 3),
  ('10000000-0000-4000-a000-000000000004', NULL, 'services', 'Services', 'briefcase', 'secondary', 4),
  ('10000000-0000-4000-a000-000000000005', NULL, 'trades', 'Trades & Construction', 'hammer', 'error', 5),
  ('10000000-0000-4000-a000-000000000006', NULL, 'health-and-wellness', 'Health & Wellness', 'heart-pulse', 'success', 6)
ON CONFLICT DO NOTHING;  -- untargeted: these seeds supply explicit ids, so a PK collision must be absorbed too

-- Level 2
INSERT INTO industries (id, parent_id, slug, name, sort_order) VALUES
  ('20000000-0000-4000-a000-000000000011', '10000000-0000-4000-a000-000000000001', 'delivery-and-logistics', 'Delivery & Logistics', 1),
  ('20000000-0000-4000-a000-000000000012', '10000000-0000-4000-a000-000000000001', 'rideshare', 'Rideshare & Passenger', 2),
  ('20000000-0000-4000-a000-000000000013', '10000000-0000-4000-a000-000000000001', 'warehouse-and-fulfillment', 'Warehouse & Fulfillment', 3),
  ('20000000-0000-4000-a000-000000000021', '10000000-0000-4000-a000-000000000002', 'restaurants', 'Restaurants', 1),
  ('20000000-0000-4000-a000-000000000022', '10000000-0000-4000-a000-000000000002', 'cafes-and-coffee', 'Cafes & Coffee', 2),
  ('20000000-0000-4000-a000-000000000023', '10000000-0000-4000-a000-000000000002', 'bars-and-nightlife', 'Bars & Nightlife', 3),
  ('20000000-0000-4000-a000-000000000024', '10000000-0000-4000-a000-000000000002', 'catering', 'Catering', 4),
  ('20000000-0000-4000-a000-000000000031', '10000000-0000-4000-a000-000000000003', 'grocery', 'Grocery & Convenience', 1),
  ('20000000-0000-4000-a000-000000000032', '10000000-0000-4000-a000-000000000003', 'apparel', 'Apparel', 2),
  ('20000000-0000-4000-a000-000000000033', '10000000-0000-4000-a000-000000000003', 'bike-shops', 'Bike Shops', 3),
  ('20000000-0000-4000-a000-000000000041', '10000000-0000-4000-a000-000000000004', 'cleaning', 'Cleaning', 1),
  ('20000000-0000-4000-a000-000000000042', '10000000-0000-4000-a000-000000000004', 'landscaping', 'Landscaping', 2),
  ('20000000-0000-4000-a000-000000000043', '10000000-0000-4000-a000-000000000004', 'staffing', 'Staffing & Temp', 3),
  ('20000000-0000-4000-a000-000000000051', '10000000-0000-4000-a000-000000000005', 'electrical', 'Electrical', 1),
  ('20000000-0000-4000-a000-000000000052', '10000000-0000-4000-a000-000000000005', 'plumbing', 'Plumbing', 2),
  ('20000000-0000-4000-a000-000000000053', '10000000-0000-4000-a000-000000000005', 'hvac', 'HVAC', 3),
  ('20000000-0000-4000-a000-000000000061', '10000000-0000-4000-a000-000000000006', 'fitness', 'Fitness & Gyms', 1),
  ('20000000-0000-4000-a000-000000000062', '10000000-0000-4000-a000-000000000006', 'clinics', 'Clinics', 2)
ON CONFLICT DO NOTHING;  -- untargeted: these seeds supply explicit ids, so a PK collision must be absorbed too

-- Level 3
INSERT INTO industries (id, parent_id, slug, name, sort_order) VALUES
  ('30000000-0000-4000-a000-000000000111', '20000000-0000-4000-a000-000000000011', 'bicycle-courier', 'Bicycle Courier', 1),
  ('30000000-0000-4000-a000-000000000112', '20000000-0000-4000-a000-000000000011', 'food-delivery', 'Food Delivery', 2),
  ('30000000-0000-4000-a000-000000000113', '20000000-0000-4000-a000-000000000011', 'package-delivery', 'Package Delivery', 3),
  ('30000000-0000-4000-a000-000000000211', '20000000-0000-4000-a000-000000000021', 'quick-service', 'Quick Service', 1),
  ('30000000-0000-4000-a000-000000000212', '20000000-0000-4000-a000-000000000021', 'full-service', 'Full Service', 2)
ON CONFLICT DO NOTHING;  -- untargeted: these seeds supply explicit ids, so a PK collision must be absorbed too

-- Update unified view to include primary_industry_id
DROP VIEW IF EXISTS user_companies_unified;
CREATE OR REPLACE VIEW user_companies_unified
WITH (security_invoker = true) AS
SELECT
  CAST('shared' AS text) as source,
  sc.id as company_id,
  CAST(NULL AS uuid) as private_company_id,
  uct.id as tracking_id,
  sc.name,
  sc.website,
  sc.careers_url,
  COALESCE(cl.address, hq.address, '') as address,
  COALESCE(cl.latitude, hq.latitude, 0) as latitude,
  COALESCE(cl.longitude, hq.longitude, 0) as longitude,
  COALESCE(cl.phone, hq.phone, '') as phone,
  COALESCE(cl.email, hq.email, '') as email,
  COALESCE(uct.contact_name, cl.contact_name, hq.contact_name, '') as contact_name,
  COALESCE(uct.contact_title, cl.contact_title, hq.contact_title, '') as contact_title,
  uct.notes,
  uct.status,
  uct.priority,
  uct.follow_up_date,
  uct.is_active,
  sc.is_verified,
  uct.user_id,
  uct.created_at,
  uct.updated_at,
  (SELECT ci.industry_id FROM company_industries ci
   WHERE ci.shared_company_id = sc.id AND ci.is_primary LIMIT 1) AS primary_industry_id
FROM user_company_tracking uct
JOIN shared_companies sc ON uct.shared_company_id = sc.id
LEFT JOIN company_locations cl ON uct.location_id = cl.id
LEFT JOIN company_locations hq ON hq.shared_company_id = sc.id AND hq.is_headquarters = true

UNION ALL

SELECT
  CAST('private' AS text) as source,
  CAST(NULL AS uuid) as company_id,
  pc.id as private_company_id,
  CAST(NULL AS uuid) as tracking_id,
  pc.name,
  pc.website,
  pc.careers_url,
  COALESCE(pc.address, '') as address,
  COALESCE(pc.latitude, 0) as latitude,
  COALESCE(pc.longitude, 0) as longitude,
  COALESCE(pc.phone, '') as phone,
  COALESCE(pc.email, '') as email,
  COALESCE(pc.contact_name, '') as contact_name,
  COALESCE(pc.contact_title, '') as contact_title,
  pc.notes,
  pc.status,
  pc.priority,
  pc.follow_up_date,
  pc.is_active,
  false as is_verified,
  pc.user_id,
  pc.created_at,
  pc.updated_at,
  (SELECT ci.industry_id FROM company_industries ci
   WHERE ci.private_company_id = pc.id AND ci.is_primary LIMIT 1) AS primary_industry_id
FROM private_companies pc;

COMMENT ON VIEW user_companies_unified IS 'Unified view combining shared tracking + private companies (Feature 012). Updated for industry taxonomy.';

GRANT SELECT ON user_companies_unified TO authenticated;

-- ═══════════════════════════════════════════════════════════════════════════
-- END FEATURE: Industry Taxonomy
-- ═══════════════════════════════════════════════════════════════════════════

-- ═══════════════════════════════════════════════════════════════════════════
-- BEGIN FEATURE: Worker Skills Taxonomy (Phase 3)
-- Discoverability-by-tagging: anon can read user_profiles iff the profile
-- has at least one user_skills row. No separate visibility column.
-- ═══════════════════════════════════════════════════════════════════════════

-- ─── skills lookup ─────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS skills (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  parent_id   UUID REFERENCES skills(id) ON DELETE RESTRICT,
  slug        VARCHAR(64) NOT NULL UNIQUE,
  name        VARCHAR(100) NOT NULL,
  icon        VARCHAR(32),
  color       VARCHAR(16),
  sort_order  INTEGER NOT NULL DEFAULT 0,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_skills_parent ON skills(parent_id);

ALTER TABLE skills ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Anyone can view skills" ON skills;
CREATE POLICY "Anyone can view skills" ON skills FOR SELECT USING (true);
-- No INSERT/UPDATE policy: RLS denies writes by default. Admin-only via service role.

GRANT SELECT ON skills TO anon;

-- ─── user_skills junction ──────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS user_skills (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     UUID NOT NULL REFERENCES user_profiles(id) ON DELETE CASCADE,
  skill_id    UUID NOT NULL REFERENCES skills(id) ON DELETE CASCADE,
  is_primary  BOOLEAN NOT NULL DEFAULT FALSE,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Composite: one row per (user, skill)
CREATE UNIQUE INDEX IF NOT EXISTS uq_user_skills ON user_skills(user_id, skill_id);
-- Partial: at most one primary per user (DB-enforced headline)
CREATE UNIQUE INDEX IF NOT EXISTS uq_user_skills_primary ON user_skills(user_id) WHERE is_primary;
-- Lookup indexes
CREATE INDEX IF NOT EXISTS idx_user_skills_skill ON user_skills(skill_id);
-- This single-column index is specifically for the EXISTS probe in the discoverability
-- policy. The composite uq_user_skills could serve, but a dedicated index is
-- cheap insurance against a future planner surprise.
CREATE INDEX IF NOT EXISTS idx_user_skills_user ON user_skills(user_id);

ALTER TABLE user_skills ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Anyone can view user_skills" ON user_skills;
CREATE POLICY "Anyone can view user_skills" ON user_skills FOR SELECT USING (true);
DROP POLICY IF EXISTS "Users manage own skills" ON user_skills;
CREATE POLICY "Users manage own skills" ON user_skills
  FOR ALL USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

GRANT SELECT ON user_skills TO anon;

-- ─── Discoverability-by-tagging policy on user_profiles ───────────────────
-- Anon sees a profile iff it has >=1 user_skills row. Tagging IS the opt-in.
-- Composes with existing authenticated policy under OR semantics.

DROP POLICY IF EXISTS "Anon views discoverable profiles" ON user_profiles;
CREATE POLICY "Anon views discoverable profiles" ON user_profiles
  FOR SELECT TO anon
  USING (EXISTS (SELECT 1 FROM user_skills us WHERE us.user_id = user_profiles.id));

-- ─── RPCs ──────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION get_skill_descendants(root_ids UUID[])
RETURNS TABLE(skill_id UUID)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public
AS $$
  WITH RECURSIVE tree AS (
    SELECT id FROM skills WHERE id = ANY(root_ids)
    UNION
    SELECT s.id FROM skills s JOIN tree t ON s.parent_id = t.id
  )
  SELECT id AS skill_id FROM tree;
$$;

CREATE OR REPLACE FUNCTION filter_workers_by_skill(root_skill_ids UUID[])
RETURNS TABLE(user_id UUID)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public
AS $$
  SELECT DISTINCT us.user_id
  FROM user_skills us
  WHERE us.skill_id IN (SELECT skill_id FROM get_skill_descendants(root_skill_ids));
$$;

-- ─── Seed: 7 trades (L1) + 23 specializations (L2) ───────────────────────
-- UUID prefix a0.../a6 for L1 trades, b01.../b23 for L2 specializations.
-- Distinct from industries prefix (10/20/30) to avoid confusion in logs.

INSERT INTO skills (id, parent_id, slug, name, icon, color, sort_order) VALUES
  -- L1: Trades
  ('a0000000-0000-4000-a000-000000000001', NULL, 'courier',        'Courier',          'bike',          'info',      1),
  ('a0000000-0000-4000-a000-000000000002', NULL, 'warehouse',      'Warehouse',        'package',       'warning',   2),
  ('a0000000-0000-4000-a000-000000000003', NULL, 'kitchen',        'Kitchen',          'chef-hat',      'error',     3),
  ('a0000000-0000-4000-a000-000000000004', NULL, 'front-of-house', 'Front of House',   'coffee',        'accent',    4),
  ('a0000000-0000-4000-a000-000000000005', NULL, 'retail-floor',   'Retail Floor',     'shopping-cart', 'secondary', 5),
  ('a0000000-0000-4000-a000-000000000006', NULL, 'bike-mechanic',  'Bike Mechanic',    'wrench',        'success',   6),
  ('a0000000-0000-4000-a000-000000000007', NULL, 'grounds-labor',  'Grounds & Labor',  'shovel',        'primary',   7),
  -- L2: Courier specializations
  ('b0000000-0000-4000-a000-000000000001', 'a0000000-0000-4000-a000-000000000001', 'food-delivery-rider', 'Food Delivery',     NULL, NULL, 1),
  ('b0000000-0000-4000-a000-000000000002', 'a0000000-0000-4000-a000-000000000001', 'package-delivery',    'Package Delivery',  NULL, NULL, 2),
  ('b0000000-0000-4000-a000-000000000003', 'a0000000-0000-4000-a000-000000000001', 'document-courier',    'Document Courier',  NULL, NULL, 3),
  -- L2: Warehouse specializations
  ('b0000000-0000-4000-a000-000000000004', 'a0000000-0000-4000-a000-000000000002', 'picker',              'Picker',            NULL, NULL, 1),
  ('b0000000-0000-4000-a000-000000000005', 'a0000000-0000-4000-a000-000000000002', 'packer',              'Packer',            NULL, NULL, 2),
  ('b0000000-0000-4000-a000-000000000006', 'a0000000-0000-4000-a000-000000000002', 'loader-unloader',     'Loader / Unloader', NULL, NULL, 3),
  ('b0000000-0000-4000-a000-000000000007', 'a0000000-0000-4000-a000-000000000002', 'forklift-operator',   'Forklift Operator', NULL, NULL, 4),
  -- L2: Kitchen specializations
  ('b0000000-0000-4000-a000-000000000008', 'a0000000-0000-4000-a000-000000000003', 'line-cook',           'Line Cook',         NULL, NULL, 1),
  ('b0000000-0000-4000-a000-000000000009', 'a0000000-0000-4000-a000-000000000003', 'prep-cook',           'Prep Cook',         NULL, NULL, 2),
  ('b0000000-0000-4000-a000-000000000010', 'a0000000-0000-4000-a000-000000000003', 'dishwasher',          'Dishwasher',        NULL, NULL, 3),
  -- L2: Front of House specializations
  ('b0000000-0000-4000-a000-000000000011', 'a0000000-0000-4000-a000-000000000004', 'server',              'Server',            NULL, NULL, 1),
  ('b0000000-0000-4000-a000-000000000012', 'a0000000-0000-4000-a000-000000000004', 'barista',             'Barista',           NULL, NULL, 2),
  ('b0000000-0000-4000-a000-000000000013', 'a0000000-0000-4000-a000-000000000004', 'bartender',           'Bartender',         NULL, NULL, 3),
  ('b0000000-0000-4000-a000-000000000014', 'a0000000-0000-4000-a000-000000000004', 'host',                'Host',              NULL, NULL, 4),
  -- L2: Retail Floor specializations
  ('b0000000-0000-4000-a000-000000000015', 'a0000000-0000-4000-a000-000000000005', 'stocker',             'Stocker',           NULL, NULL, 1),
  ('b0000000-0000-4000-a000-000000000016', 'a0000000-0000-4000-a000-000000000005', 'cashier',             'Cashier',           NULL, NULL, 2),
  ('b0000000-0000-4000-a000-000000000017', 'a0000000-0000-4000-a000-000000000005', 'sales-associate',     'Sales Associate',   NULL, NULL, 3),
  -- L2: Bike Mechanic specializations
  ('b0000000-0000-4000-a000-000000000018', 'a0000000-0000-4000-a000-000000000006', 'repair-tech',         'Repair Tech',       NULL, NULL, 1),
  ('b0000000-0000-4000-a000-000000000019', 'a0000000-0000-4000-a000-000000000006', 'assembly',            'Assembly',          NULL, NULL, 2),
  ('b0000000-0000-4000-a000-000000000020', 'a0000000-0000-4000-a000-000000000006', 'wheel-builder',       'Wheel Builder',     NULL, NULL, 3),
  -- L2: Grounds & Labor specializations
  ('b0000000-0000-4000-a000-000000000021', 'a0000000-0000-4000-a000-000000000007', 'mover',               'Mover',             NULL, NULL, 1),
  ('b0000000-0000-4000-a000-000000000022', 'a0000000-0000-4000-a000-000000000007', 'landscaper',          'Landscaper',        NULL, NULL, 2),
  ('b0000000-0000-4000-a000-000000000023', 'a0000000-0000-4000-a000-000000000007', 'cleaner',             'Cleaner',           NULL, NULL, 3)
ON CONFLICT DO NOTHING;  -- untargeted: these seeds supply explicit ids, so a PK collision must be absorbed too

-- ═══════════════════════════════════════════════════════════════════════════
-- END FEATURE: Worker Skills Taxonomy
-- ═══════════════════════════════════════════════════════════════════════════

-- ═══════════════════════════════════════════════════════════════════════════
-- FEATURE: Resume Upload & Profile Visibility (Source: Model A, B's defensive patterns applied)
-- ═══════════════════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS worker_resumes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  label TEXT NOT NULL CHECK (length(label) >= 1 AND length(label) <= 100),
  storage_path TEXT NOT NULL,
  file_name TEXT NOT NULL CHECK (length(file_name) >= 1 AND length(file_name) <= 255),
  mime_type TEXT NOT NULL CHECK (mime_type IN (
    'application/pdf',
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'application/rtf',
    'image/jpeg',
    'image/png'
  )),
  file_size INTEGER NOT NULL CHECK (file_size > 0 AND file_size <= 10485760),
  is_default BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_worker_resumes_one_default
  ON worker_resumes (user_id) WHERE is_default = TRUE;

CREATE INDEX IF NOT EXISTS idx_worker_resumes_storage_path
  ON worker_resumes (storage_path);

CREATE INDEX IF NOT EXISTS idx_worker_resumes_user_id
  ON worker_resumes (user_id);

DROP TRIGGER IF EXISTS update_worker_resumes_updated_at ON worker_resumes;
CREATE TRIGGER update_worker_resumes_updated_at
  BEFORE UPDATE ON worker_resumes
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

-- Server-side resume limit enforcement (fixes client-only enforcement in Model A)
CREATE OR REPLACE FUNCTION check_resume_limit()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF (SELECT count(*) FROM worker_resumes WHERE user_id = NEW.user_id) >= 5 THEN
    RAISE EXCEPTION 'Maximum 5 resumes per worker';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS enforce_resume_limit ON worker_resumes;
CREATE TRIGGER enforce_resume_limit
  BEFORE INSERT ON worker_resumes
  FOR EACH ROW EXECUTE FUNCTION check_resume_limit();

ALTER TABLE worker_resumes ENABLE ROW LEVEL SECURITY;

GRANT SELECT, INSERT, UPDATE, DELETE ON worker_resumes TO authenticated;

CREATE TABLE IF NOT EXISTS worker_visibility (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  profile_public BOOLEAN NOT NULL DEFAULT TRUE,
  resume_visible_to TEXT NOT NULL DEFAULT 'none'
    CHECK (resume_visible_to IN ('none', 'applied', 'all_employers')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

DROP TRIGGER IF EXISTS update_worker_visibility_updated_at ON worker_visibility;
CREATE TRIGGER update_worker_visibility_updated_at
  BEFORE UPDATE ON worker_visibility
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

ALTER TABLE worker_visibility ENABLE ROW LEVEL SECURITY;

GRANT SELECT, INSERT, UPDATE ON worker_visibility TO authenticated;

CREATE OR REPLACE FUNCTION can_access_resume(
  p_storage_path TEXT,
  p_viewer_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER STABLE
SET search_path = public
AS $$
DECLARE
  v_resume RECORD;
  v_visibility TEXT;
  v_viewer_role TEXT;
BEGIN
  -- The viewer is an argument, so without this check any caller could pass
  -- someone else's id and ask what that person may see. Callers may only ask
  -- about themselves (the storage policy below passes auth.uid()).
  IF auth.uid() IS NULL OR p_viewer_id IS DISTINCT FROM auth.uid() THEN
    RETURN FALSE;
  END IF;

  SELECT wr.id, wr.user_id, wr.is_default, wv.resume_visible_to
  INTO v_resume
  FROM worker_resumes wr
  LEFT JOIN worker_visibility wv ON wv.user_id = wr.user_id
  WHERE wr.storage_path = p_storage_path;

  IF NOT FOUND THEN RETURN FALSE; END IF;

  IF v_resume.user_id = p_viewer_id THEN RETURN TRUE; END IF;

  v_visibility := COALESCE(v_resume.resume_visible_to, 'none');

  IF v_visibility = 'none' THEN RETURN FALSE; END IF;

  IF v_visibility = 'all_employers' THEN
    IF NOT v_resume.is_default THEN RETURN FALSE; END IF;
    SELECT role INTO v_viewer_role FROM user_profiles WHERE id = p_viewer_id;
    RETURN v_viewer_role = 'employer';
  END IF;

  IF v_visibility = 'applied' THEN
    RETURN EXISTS (
      SELECT 1 FROM job_applications ja
      WHERE ja.resume_id = v_resume.id
        AND (
          EXISTS (
            SELECT 1 FROM user_company_tracking uct
            WHERE uct.shared_company_id = ja.shared_company_id
              AND uct.user_id = p_viewer_id
          )
          OR EXISTS (
            SELECT 1 FROM private_companies pc
            WHERE pc.id = ja.private_company_id
              AND pc.user_id = p_viewer_id
          )
        )
    );
  END IF;

  RETURN FALSE;
END;
$$;

DROP POLICY IF EXISTS "Workers manage own resumes" ON worker_resumes;
DROP POLICY IF EXISTS "Authorized users read resume metadata" ON worker_resumes;

CREATE POLICY "Workers manage own resumes"
ON worker_resumes FOR ALL TO authenticated
USING (auth.uid() = user_id)
WITH CHECK (auth.uid() = user_id);

CREATE POLICY "Authorized users read resume metadata"
ON worker_resumes FOR SELECT TO authenticated
USING (can_access_resume(storage_path, auth.uid()));

DROP POLICY IF EXISTS "Workers manage own visibility" ON worker_visibility;
DROP POLICY IF EXISTS "Authenticated users read visibility" ON worker_visibility;

CREATE POLICY "Workers manage own visibility"
ON worker_visibility FOR ALL TO authenticated
USING (auth.uid() = user_id)
WITH CHECK (auth.uid() = user_id);

CREATE POLICY "Authenticated users read visibility"
ON worker_visibility FOR SELECT TO authenticated
USING (true);

CREATE OR REPLACE FUNCTION set_default_resume(p_resume_id UUID)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id UUID;
BEGIN
  SELECT user_id INTO v_user_id
  FROM worker_resumes
  WHERE id = p_resume_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Resume not found';
  END IF;

  IF v_user_id != auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  UPDATE worker_resumes SET is_default = FALSE
  WHERE user_id = v_user_id AND is_default = TRUE;

  UPDATE worker_resumes SET is_default = TRUE
  WHERE id = p_resume_id;
END;
$$;

CREATE OR REPLACE FUNCTION get_worker_profile_for_employer(
  p_worker_id UUID,
  p_viewer_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER STABLE
SET search_path = public
AS $$
DECLARE
  v_visibility RECORD;
  v_profile RECORD;
  v_resume RECORD;
  v_access TEXT := 'none';
  v_reason TEXT := NULL;
BEGIN
  -- The viewer is an argument, so without this check any caller could pass an
  -- employer's id and read a worker's profile and resume details as them.
  IF auth.uid() IS NULL OR p_viewer_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  SELECT profile_public, resume_visible_to INTO v_visibility
  FROM worker_visibility
  WHERE user_id = p_worker_id;

  IF NOT FOUND THEN
    v_visibility.profile_public := TRUE;
    v_visibility.resume_visible_to := 'none';
  END IF;

  IF NOT v_visibility.profile_public THEN
    RETURN jsonb_build_object(
      'profile', NULL,
      'resume_access', 'none',
      'resume', NULL,
      'access_reason', NULL
    );
  END IF;

  SELECT id, display_name, bio, avatar_url
  INTO v_profile
  FROM user_profiles
  WHERE id = p_worker_id;

  IF v_visibility.resume_visible_to = 'all_employers' THEN
    IF EXISTS (SELECT 1 FROM user_profiles WHERE id = p_viewer_id AND role = 'employer') THEN
      v_access := 'download';
      v_reason := 'visible_to_all';
      SELECT id, label, file_name, storage_path, file_size, mime_type
      INTO v_resume
      FROM worker_resumes
      WHERE user_id = p_worker_id AND is_default = TRUE;
    END IF;

  ELSIF v_visibility.resume_visible_to = 'applied' THEN
    SELECT wr.id, wr.label, wr.file_name, wr.storage_path, wr.file_size, wr.mime_type
    INTO v_resume
    FROM job_applications ja
    JOIN worker_resumes wr ON wr.id = ja.resume_id
    WHERE ja.user_id = p_worker_id
      AND ja.resume_id IS NOT NULL
      AND (
        EXISTS (
          SELECT 1 FROM user_company_tracking uct
          WHERE uct.shared_company_id = ja.shared_company_id
            AND uct.user_id = p_viewer_id
        )
        OR EXISTS (
          SELECT 1 FROM private_companies pc
          WHERE pc.id = ja.private_company_id
            AND pc.user_id = p_viewer_id
        )
      )
    ORDER BY ja.created_at DESC
    LIMIT 1;

    IF v_resume.id IS NOT NULL THEN
      v_access := 'download';
      v_reason := 'applied_to_your_company';
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'profile', jsonb_build_object(
      'id', v_profile.id,
      'display_name', v_profile.display_name,
      'bio', v_profile.bio,
      'avatar_url', v_profile.avatar_url
    ),
    'resume_access', v_access,
    'resume', CASE WHEN v_resume.id IS NOT NULL THEN jsonb_build_object(
      'id', v_resume.id,
      'label', v_resume.label,
      'file_name', v_resume.file_name,
      'storage_path', v_resume.storage_path,
      'file_size', v_resume.file_size,
      'mime_type', v_resume.mime_type
    ) ELSE NULL END,
    'access_reason', v_reason
  );
END;
$$;

ALTER TABLE job_applications
  ADD COLUMN IF NOT EXISTS resume_id UUID REFERENCES worker_resumes(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_job_applications_resume_id
  ON job_applications (resume_id) WHERE resume_id IS NOT NULL;

-- ============================================================================
-- FEATURE 063 (continued): employer access objects
-- Defined here, not with the rest of Feature 063, because the view projects
-- job_applications.resume_id which is not added until just above.
-- ============================================================================

-- security_invoker is left at its default (false) so the view runs as its owner
-- and is not filtered by the owner-only RLS on the base table. That makes the
-- WHERE clause below the ONLY authorization gate — treat it as security code.
-- DROP first: CREATE OR REPLACE VIEW cannot remove or reorder columns, so
-- narrowing this projection later would fail against an existing view.
DROP VIEW IF EXISTS employer_applications;
CREATE VIEW employer_applications AS
SELECT
  ja.id,
  ja.user_id,
  ja.shared_company_id,
  ja.position_title,
  ja.work_location_type,
  ja.status,
  ja.outcome,
  ja.date_applied,
  ja.interview_date,
  ja.follow_up_date,
  ja.resume_id,
  ja.is_active,
  ja.created_at,
  ja.updated_at
  -- DELIBERATELY OMITTED: notes, priority, job_link, position_url, status_url.
  -- These belong to the job seeker's private tracking, not to the employer.
  -- Adding a column here exposes it to every employer linked to the company.
FROM job_applications ja
WHERE ja.shared_company_id IN (
  SELECT ecl.shared_company_id FROM employer_company_links ecl
  WHERE ecl.user_id = auth.uid()
);

REVOKE ALL ON employer_applications FROM anon;
GRANT SELECT ON employer_applications TO authenticated;

COMMENT ON VIEW employer_applications IS
  'Employer-facing projection of job_applications. Excludes the job seekers private notes/priority/tracking URLs. Authorization is the WHERE clause, not RLS.';

-- The only write an employer needs: advance the pipeline. Validates the link
-- itself rather than trusting the caller, and touches only status/outcome.
CREATE OR REPLACE FUNCTION employer_update_application_status(
  p_application_id UUID,
  p_status TEXT,
  p_outcome TEXT DEFAULT NULL
)
RETURNS VOID
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql
AS $$
DECLARE
  v_company_id UUID;
BEGIN
  IF p_status IS NOT NULL AND p_status NOT IN
     ('not_applied','applied','screening','interviewing','offer','closed') THEN
    RAISE EXCEPTION 'Invalid status: %', p_status;
  END IF;

  IF p_outcome IS NOT NULL AND p_outcome NOT IN
     ('pending','hired','rejected','withdrawn','ghosted','offer_declined') THEN
    RAISE EXCEPTION 'Invalid outcome: %', p_outcome;
  END IF;

  SELECT ja.shared_company_id INTO v_company_id
  FROM job_applications ja
  WHERE ja.id = p_application_id;

  IF v_company_id IS NULL THEN
    RAISE EXCEPTION 'Application not found or not linked to a shared company';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM employer_company_links ecl
    WHERE ecl.user_id = auth.uid() AND ecl.shared_company_id = v_company_id
  ) THEN
    RAISE EXCEPTION 'Not authorized for this company'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  UPDATE job_applications
  SET status = COALESCE(p_status, status),
      outcome = COALESCE(p_outcome, outcome),
      updated_at = NOW()
  WHERE id = p_application_id;
END;
$$;

REVOKE ALL ON FUNCTION employer_update_application_status(UUID, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION employer_update_application_status(UUID, TEXT, TEXT) TO authenticated;

COMMENT ON FUNCTION employer_update_application_status(UUID, TEXT, TEXT) IS
  'Only sanctioned employer write to job_applications: status/outcome, after verifying the employer_company_links row.';

-- storage.buckets schema varies across Supabase versions: older self-hosted
-- images lack the `public` column. Buckets default to non-public on both
-- schemas, so omit it. (Was: INSERT ... (id, name, public) — failed locally
-- and rolled back the entire migration transaction.)
INSERT INTO storage.buckets (id, name)
VALUES ('resumes', 'resumes')
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "Workers upload own resumes" ON storage.objects;
DROP POLICY IF EXISTS "Workers update own resumes" ON storage.objects;
DROP POLICY IF EXISTS "Workers delete own resumes" ON storage.objects;
DROP POLICY IF EXISTS "Authorized users read resumes" ON storage.objects;

CREATE POLICY "Workers upload own resumes"
ON storage.objects FOR INSERT TO authenticated
WITH CHECK (
  bucket_id = 'resumes'
  AND auth.uid()::text = (storage.foldername(name))[1]
);

CREATE POLICY "Workers update own resumes"
ON storage.objects FOR UPDATE TO authenticated
USING (
  bucket_id = 'resumes'
  AND auth.uid()::text = (storage.foldername(name))[1]
);

CREATE POLICY "Workers delete own resumes"
ON storage.objects FOR DELETE TO authenticated
USING (
  bucket_id = 'resumes'
  AND auth.uid()::text = (storage.foldername(name))[1]
);

CREATE POLICY "Authorized users read resumes"
ON storage.objects FOR SELECT TO authenticated
USING (
  bucket_id = 'resumes'
  AND can_access_resume(name, auth.uid())
);

-- ═══════════════════════════════════════════════════════════════════════════
-- END FEATURE: Resume Upload & Profile Visibility
-- ═══════════════════════════════════════════════════════════════════════════

-- ═══════════════════════════════════════════════════════════════════════════
-- HARDENING: PostGIS reference data is read-only to clients
-- ═══════════════════════════════════════════════════════════════════════════
--
-- spatial_ref_sys is the only table in this schema with RLS disabled — it is
-- PostGIS-owned reference data, not application data. Supabase's default
-- privileges still grant ALL on it to anon and authenticated, and with no RLS
-- there is nothing else in the way: an unauthenticated DELETE against it
-- succeeds and removes SRID definitions.
--
-- That is load-bearing here. assign_user_metro_area() casts through
-- ST_SetSRID(..., 4326), so losing SRID rows breaks home-location handling and
-- every geography comparison the product depends on.
--
-- ⚠️ THIS ONLY TAKES EFFECT WHERE WE OWN THE TABLE (local / self-hosted).
--
-- On hosted Supabase, spatial_ref_sys is owned by `supabase_admin` and the
-- migration runs as `postgres`. Postgres treats a REVOKE issued by a non-owner
-- without grant option as a SILENT NO-OP — it returns success and changes
-- nothing — and ALTER TABLE ... ENABLE ROW LEVEL SECURITY fails outright with
-- "must be owner of table spatial_ref_sys".
--
-- Verified on the live project: after running this, anon still holds
-- arwdDxtm and an unauthenticated DELETE still removes rows. Locally it does
-- work, because the dev image runs migrations as the owner — which means the
-- local test passes for a reason that does not hold in production. Do not read
-- a green local run as proof for the hosted project.
--
-- This is a Supabase platform limitation, not something the project role can
-- fix. Tracked separately; the practical exposure is that a client can damage
-- PostGIS SRID reference data, which is restorable but would break every
-- geography comparison until it is.
--
-- Kept because it is correct and effective on local and self-hosted.
-- Guarded so it runs after CREATE EXTENSION postgis and no-ops without PostGIS.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_class
    WHERE relname = 'spatial_ref_sys' AND relnamespace = 'public'::regnamespace
  ) THEN
    -- Everything except SELECT. TRIGGER would let a client attach a trigger to
    -- PostGIS reference data; REFERENCES lets them wire foreign keys into it.
    BEGIN
      EXECUTE 'REVOKE INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER, REFERENCES ON public.spatial_ref_sys FROM anon, authenticated';
    EXCEPTION WHEN insufficient_privilege THEN
      RAISE NOTICE 'spatial_ref_sys hardening skipped: not the table owner (expected on hosted Supabase)';
    END;
  END IF;
END $$;

-- ═══════════════════════════════════════════════════════════════════════════
-- HARDENING: who may call our SECURITY DEFINER functions over the REST API
-- ═══════════════════════════════════════════════════════════════════════════
--
-- A SECURITY DEFINER function runs with its owner's rights, not the caller's.
-- Supabase exposes every public-schema function at /rest/v1/rpc/<name>, and its
-- default privileges grant EXECUTE on new functions to `anon` (a visitor holding
-- only the public anon key). Earlier blocks wrote `REVOKE ... FROM PUBLIC`, which
-- does NOT remove that direct grant to `anon`, so the security advisor still
-- reported every function as callable without signing in.
--
-- Most functions already refuse a caller with no auth.uid() (it never matches a
-- stored id), so this changes nothing for them in practice; it closes the door
-- instead of relying on each body. The rules, applied to every SECURITY DEFINER
-- function in `public` that this role owns (extension functions are skipped):
--   * anon: none, except the two login rate-limit functions, which run before
--     anyone has signed in.
--   * authenticated: all, except trigger functions (the database fires them;
--     nobody needs to call them) and the two internal jobs
--     close_stale_time_entries (called by other definer functions, which run as
--     the owner) and cleanup_old_audit_logs (scheduled maintenance).
--   * service_role and the owner are untouched.
-- Idempotent: safe to re-run.
DO $$
DECLARE
  f RECORD;
BEGIN
  FOR f IN
    SELECT p.oid::regprocedure AS sig,
           p.proname,
           (p.prorettype = 'trigger'::regtype) AS is_trigger
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.prosecdef
      AND p.prokind = 'f'
      AND pg_get_userbyid(p.proowner) = current_user
      AND NOT EXISTS (
        SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e'
      )
  LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', f.sig);

    IF f.proname IN ('check_rate_limit', 'record_failed_attempt') THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO anon', f.sig);
    END IF;

    IF f.is_trigger OR f.proname IN ('close_stale_time_entries', 'cleanup_old_audit_logs') THEN
      EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM authenticated', f.sig);
    ELSE
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', f.sig);
    END IF;
  END LOOP;
END $$;

-- Commit the transaction - everything succeeded
COMMIT;
