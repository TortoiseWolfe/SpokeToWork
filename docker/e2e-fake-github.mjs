// A stand-in for GitHub's sign-in, for the throwaway E2E stack only.
//
// GoTrue (the sign-in service) is pointed here with
// GOTRUE_EXTERNAL_GITHUB_URL, so the real "Continue with GitHub" round trip
// runs: authorize page, redirect back with a code, code exchanged for a token,
// token used to read the profile. Nothing here is a real account or secret.
//
// Who is "signed in to GitHub" is chosen by the test with a cookie named
// fake_github_email on this server's address.

// A code works once, as GitHub's do.
const encode = (email) => `${btoa(email)}.${crypto.randomUUID()}`;
const spent = new Set();

const json = (body, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });

function emailFromToken(req) {
  const [, token] = (req.headers.get('Authorization') ?? '').split(' ');
  return token ? atob(token) : null;
}

// A stable number for an address, as GitHub's user id is stable.
function idFor(email) {
  let hash = 0;
  for (const ch of email) hash = (hash * 31 + ch.charCodeAt(0)) >>> 0;
  return hash;
}

Deno.serve({ port: 54399, hostname: '0.0.0.0' }, async (req) => {
  const url = new URL(req.url);

  if (url.pathname === '/health') return new Response('ok');

  if (url.pathname === '/login/oauth/authorize') {
    const redirectUri = url.searchParams.get('redirect_uri');
    const cookie = req.headers.get('Cookie') ?? '';
    const email = cookie.match(/fake_github_email=([^;]+)/)?.[1];
    if (!redirectUri || !email) {
      return new Response('No redirect_uri, or no fake_github_email cookie', {
        status: 400,
      });
    }
    const back = new URL(redirectUri);
    back.searchParams.set('code', encode(decodeURIComponent(email)));
    back.searchParams.set('state', url.searchParams.get('state') ?? '');
    return new Response(null, {
      status: 302,
      headers: { Location: back.toString() },
    });
  }

  if (url.pathname === '/login/oauth/access_token' && req.method === 'POST') {
    const code = new URLSearchParams(await req.text()).get('code');
    if (!code || spent.has(code)) {
      return json({ error: 'bad_verification_code' }, 400);
    }
    spent.add(code);
    const token = code.split('.')[0];
    return json({ access_token: token, token_type: 'bearer', scope: '' });
  }

  const email = emailFromToken(req);
  if (email && url.pathname === '/api/v3/user') {
    const login = email.split('@')[0];
    return json({ id: idFor(email), login, name: login, email });
  }
  if (email && url.pathname === '/api/v3/user/emails') {
    return json([{ email, primary: true, verified: true }]);
  }

  return new Response('Not found', { status: 404 });
});
