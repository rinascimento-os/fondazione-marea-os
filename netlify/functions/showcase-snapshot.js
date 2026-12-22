// Daily refresh of the public showcase snapshot, scheduled in netlify.toml.
//
// No auth check: Netlify delivers scheduled runs as plain HTTP requests without
// our bearer token, and does not expose scheduled functions at a public URL.
// On-demand refreshes go through `showcase-refresh`, which requires an admin.
//
// Env vars (set in Netlify, no VITE_ prefix):
//   SUPABASE_URL              — same value as VITE_SUPABASE_URL
//   SUPABASE_SERVICE_ROLE_KEY — service role secret (storage write + db read)

const { createClient } = require('@supabase/supabase-js')
const { fetchAndUpload } = require('../../src/lib/showcase-publish.js')

const SUPABASE_URL = process.env.SUPABASE_URL || process.env.VITE_SUPABASE_URL
const SERVICE_ROLE_KEY = process.env.SUPABASE_SERVICE_ROLE_KEY

function json(statusCode, body) {
  return {
    statusCode,
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  }
}

exports.handler = async () => {
  if (!SUPABASE_URL || !SERVICE_ROLE_KEY) {
    console.error('[showcase-snapshot] missing Supabase env vars')
    return json(500, { error: 'Server is missing Supabase env vars' })
  }

  const client = createClient(SUPABASE_URL, SERVICE_ROLE_KEY, {
    auth: { persistSession: false, autoRefreshToken: false },
  })

  try {
    const result = await fetchAndUpload(client)
    console.log('[showcase-snapshot] published:', result)
    return json(200, { ok: true, ...result })
  } catch (e) {
    console.error('[showcase-snapshot] failed:', e)
    return json(500, { error: e.message || 'Snapshot failed' })
  }
}
