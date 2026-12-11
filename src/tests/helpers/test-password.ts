/**
 * A password for tests that need one. It is the TEST_USER_PRIMARY_PASSWORD
 * from the environment when that is set, and a fresh random one for this run
 * otherwise, so no password is written down in the repository (#1550).
 * Tests that only need *a* password (key derivation, breach-check mocks) work
 * with either; tests that sign in to a real database need the environment
 * value and skip themselves when it is missing.
 */
import { randomUUID } from 'node:crypto';

/** A fresh random password for this run. */
export function randomPassword(): string {
  return `Aa1!${randomUUID()}`;
}

/** The environment's primary test password, or a per-run random one. */
export const TEST_PASSWORD: string =
  process.env.TEST_USER_PRIMARY_PASSWORD || randomPassword();
