/**
 * Supabase Admin Utilities for E2E Tests
 *
 * Runs SQL as a superuser to bypass RLS for test data setup. Two routes:
 *  - cloud project (https://<ref>.supabase.co): Management API, needs
 *    SUPABASE_ACCESS_TOKEN
 *  - local stack (localhost / supabase-kong): postgres-meta behind Kong at
 *    /pg/query, needs SUPABASE_SERVICE_ROLE_KEY. This is the route CI uses.
 *
 * Feature: 062-fix-e2e-auth
 */

import 'dotenv/config';

const SUPABASE_URL = process.env.NEXT_PUBLIC_SUPABASE_URL;
const ACCESS_TOKEN = process.env.SUPABASE_ACCESS_TOKEN;
const SERVICE_KEY = process.env.SUPABASE_SERVICE_ROLE_KEY;
const PROJECT_REF = SUPABASE_URL?.match(/https:\/\/([^.]+)\.supabase\.co/)?.[1];

/** True when the app under test talks to a local Supabase stack. */
export const IS_LOCAL_SUPABASE =
  !!SUPABASE_URL &&
  /^https?:\/\/(localhost|127\.0\.0\.1|supabase-kong)(:\d+)?(\/|$)/.test(
    SUPABASE_URL
  );

/** True when executeSQL can reach a database (cloud or local). */
export const HAS_SQL_ACCESS = IS_LOCAL_SUPABASE
  ? !!SERVICE_KEY
  : !!PROJECT_REF && !!ACCESS_TOKEN;

/** Where executeSQL sends queries, with the headers it needs. */
function sqlEndpoint(): { url: string; headers: Record<string, string> } {
  if (IS_LOCAL_SUPABASE) {
    return {
      url: `${SUPABASE_URL!.replace(/\/$/, '')}/pg/query`,
      headers: {
        apikey: SERVICE_KEY!,
        Authorization: `Bearer ${SERVICE_KEY}`,
        'Content-Type': 'application/json',
      },
    };
  }
  return {
    url: `https://api.supabase.com/v1/projects/${PROJECT_REF}/database/query`,
    headers: {
      Authorization: `Bearer ${ACCESS_TOKEN}`,
      'Content-Type': 'application/json',
    },
  };
}

/**
 * Escape a string for safe SQL interpolation.
 * Prevents SQL injection by escaping single quotes and backslashes.
 */
export function escapeSQL(value: string): string {
  // Escape backslashes first, then single quotes
  return value.replace(/\\/g, '\\\\').replace(/'/g, "''");
}

/**
 * Execute SQL via the Supabase Management API (cloud) or postgres-meta behind
 * Kong (local stack). Both paths bypass RLS.
 */
export async function executeSQL(
  query: string,
  retries = 5,
  baseDelay = 2000
): Promise<unknown[]> {
  if (!HAS_SQL_ACCESS) {
    console.log('Skipping SQL: Missing SUPABASE_URL or ACCESS_TOKEN');
    return [];
  }

  const { url, headers } = sqlEndpoint();
  for (let attempt = 0; attempt <= retries; attempt++) {
    const response = await fetch(url, {
      method: 'POST',
      headers,
      body: JSON.stringify({ query }),
    });

    if (response.ok) {
      return response.json();
    }

    // Handle rate limiting with exponential backoff + jitter
    if (response.status === 429 && attempt < retries) {
      const delay = baseDelay * Math.pow(2, attempt) + Math.random() * 1000;
      console.log(
        `Rate limited (attempt ${attempt + 1}/${retries}), retrying in ${Math.round(delay)}ms...`
      );
      await new Promise((r) => setTimeout(r, delay));
      continue;
    }

    const errorText = await response.text();

    // Programming errors are ALWAYS a bug in the test, never a legitimate
    // runtime state — and swallowing them into `[]` is indistinguishable from
    // "the query ran and matched nothing". That is not hypothetical: a query
    // against a non-existent `connections` table (the table is
    // `user_connections`) returned [] for weeks, and the caller reported it as
    // "the UI claimed success but no row was written — silent send failure".
    // A test bug impersonated a data-loss bug and kept main red.
    //
    // These SQLSTATEs are fatal. Everything else (transient 5xx, permissions,
    // exhausted retries) keeps the tolerant behaviour the 85 call sites rely
    // on, so cleanup helpers still degrade gracefully.
    //   42P01 undefined_table    42703 undefined_column
    //   42601 syntax_error       42883 undefined_function
    if (/\b(42P01|42703|42601|42883)\b/.test(errorText)) {
      throw new Error(
        `SQL is malformed — this is a bug in the test, not a data condition.\n` +
          `Query: ${query}\nResponse: ${response.status} ${errorText}`
      );
    }

    console.warn(`SQL warning: ${response.status} - ${errorText}`);
    return [];
  }

  return [];
}

// Home the route specs assert on (route-home-connection.spec.ts expects route
// geometry to start here). The live database's test user had this saved; a fresh
// local database has none, so seed the same point instead of a Chattanooga one.
const TEST_HOME_LAT = 35.1778384;
const TEST_HOME_LNG = -84.8353553;

/**
 * Same route as executeSQL, but a failed query throws instead of returning [].
 * For specs that must not continue on a failed setup or assertion query.
 */
export async function executeSQLStrict(
  query: string,
  retries = 5,
  baseDelay = 2000
): Promise<unknown[]> {
  if (!HAS_SQL_ACCESS) {
    throw new Error('SQL failed: no SQL access (missing URL or credentials)');
  }
  const { url, headers } = sqlEndpoint();
  for (let attempt = 0; attempt <= retries; attempt++) {
    const response = await fetch(url, {
      method: 'POST',
      headers,
      body: JSON.stringify({ query }),
    });

    if (response.ok) {
      return response.json();
    }

    // Handle rate limiting with exponential backoff
    if (response.status === 429 && attempt < retries) {
      const delay = baseDelay * Math.pow(2, attempt);
      console.log(`Rate limited, retrying in ${delay}ms...`);
      await new Promise((r) => setTimeout(r, delay));
      continue;
    }

    const errorText = await response.text();
    throw new Error(`SQL failed: ${response.status} - ${errorText}`);
  }

  throw new Error('Exhausted retries');
}

/**
 * Ensure test user has routes for route E2E tests
 *
 * Creates 3 routes if user has less than 2 routes.
 * Routes use test user's home coordinates.
 */
export async function ensureTestRoutes(userEmail: string): Promise<void> {
  if (!HAS_SQL_ACCESS) {
    console.log('Skipping route setup: no SQL access');
    return;
  }

  console.log('Checking test routes...');

  // Get user ID and check existing routes
  // Home location lives in user_home_locations, not user_profiles — the
  // columns were split off user_profiles (dropped there) so that no
  // cross-user read path can expose a job seeker's home address.
  const result = (await executeSQL(`
    SELECT
      u.id as user_id,
      uhl.home_latitude,
      uhl.home_longitude,
      (SELECT COUNT(*) FROM bicycle_routes br WHERE br.user_id = u.id) as route_count
    FROM auth.users u
    LEFT JOIN user_home_locations uhl ON uhl.user_id = u.id
    WHERE u.email = '${escapeSQL(userEmail)}'
  `)) as Array<{
    user_id: string;
    home_latitude: number | null;
    home_longitude: number | null;
    route_count: string;
  }>;

  if (!result?.[0]?.user_id) {
    console.log('Test user not found, skipping route setup');
    return;
  }

  const { user_id, home_latitude, home_longitude, route_count } = result[0];
  const existingRoutes = parseInt(route_count || '0', 10);

  // Seeded routes need a drawn path (route_geometry) or the map has no
  // `route-*` layers and no start/end markers to assert on, and the primary
  // user needs a saved home so the home marker renders. Both statements are
  // idempotent and run on every setup, including when the routes already exist.
  const seedGeometryAndHome = async (
    homeLat: number,
    homeLng: number
  ): Promise<void> => {
    await executeSQL(`
      INSERT INTO user_home_locations (user_id, home_address, home_latitude, home_longitude)
      VALUES ('${escapeSQL(user_id)}', 'Chattanooga, TN', ${homeLat}, ${homeLng})
      ON CONFLICT (user_id) DO NOTHING
    `);
    await executeSQL(`
      UPDATE bicycle_routes
      SET route_geometry = jsonb_build_object(
        'type', 'LineString',
        'coordinates', jsonb_build_array(
          jsonb_build_array(start_longitude, start_latitude),
          jsonb_build_array(end_longitude, end_latitude)
        )
      )
      WHERE user_id = '${escapeSQL(user_id)}'
        AND is_system_route = FALSE
        AND route_geometry IS NULL
        AND name IN ('Downtown Loop', 'River Trail', 'East Side Route')
    `);
    // The map draws the glow layer only for the user's active route
    // (active_route_planning, one row per user). A fresh database has none,
    // so make "Downtown Loop" active unless the user already chose one.
    await executeSQL(`
      INSERT INTO active_route_planning (user_id, route_id)
      SELECT '${escapeSQL(user_id)}', br.id
      FROM bicycle_routes br
      WHERE br.user_id = '${escapeSQL(user_id)}'
        AND br.is_system_route = FALSE
        AND br.name = 'Downtown Loop'
      LIMIT 1
      ON CONFLICT (user_id) DO NOTHING
    `);
  };

  if (existingRoutes >= 2) {
    console.log(`Test user has ${existingRoutes} routes`);
    await seedGeometryAndHome(
      home_latitude ?? TEST_HOME_LAT,
      home_longitude ?? TEST_HOME_LNG
    );
    return;
  }

  console.log(
    `Test user has ${existingRoutes} routes, creating test routes...`
  );

  // Use the user's real home, or fall back to Chattanooga. Log the fallback:
  // while this query was reading dropped columns it always fell through here,
  // so route E2E seeded fixed coordinates and passed regardless of the data.
  if (home_latitude == null || home_longitude == null) {
    console.log(
      `No home location for ${userEmail} — seeding routes from the fixture home coordinates`
    );
  }
  const homeLat = home_latitude ?? TEST_HOME_LAT;
  const homeLng = home_longitude ?? TEST_HOME_LNG;

  const routes = [
    {
      name: 'Downtown Loop',
      color: '#3B82F6',
      startLat: homeLat,
      startLng: homeLng,
      endLat: homeLat + 0.01,
      endLng: homeLng + 0.01,
    },
    {
      name: 'River Trail',
      color: '#10B981',
      startLat: homeLat,
      startLng: homeLng,
      endLat: homeLat + 0.02,
      endLng: homeLng - 0.01,
    },
    {
      name: 'East Side Route',
      color: '#F59E0B',
      startLat: homeLat,
      startLng: homeLng,
      endLat: homeLat - 0.01,
      endLng: homeLng + 0.02,
    },
  ];

  for (const route of routes) {
    await executeSQL(`
      INSERT INTO bicycle_routes (
        user_id, name, color, is_active, is_system_route,
        start_latitude, start_longitude, end_latitude, end_longitude,
        created_at, updated_at
      )
      SELECT
        '${escapeSQL(user_id)}', '${escapeSQL(route.name)}', '${escapeSQL(route.color)}', TRUE, FALSE,
        ${route.startLat}, ${route.startLng}, ${route.endLat}, ${route.endLng},
        NOW(), NOW()
      WHERE NOT EXISTS (
        SELECT 1 FROM bicycle_routes WHERE user_id = '${escapeSQL(user_id)}' AND name = '${escapeSQL(route.name)}'
      )
    `);
  }

  await seedGeometryAndHome(homeLat, homeLng);

  console.log(`Created ${routes.length} test routes for ${userEmail}`);
}
