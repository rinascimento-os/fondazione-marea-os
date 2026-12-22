// On-demand refresh of the public showcase snapshot, called by the sidebar's
// "Aggiorna" button. Separate from `showcase-snapshot` because Netlify blocks
// direct URL calls to scheduled functions.
//
// Caller must be an authenticated admin (verified via Authorization header).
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

exports.handler = async (event) => {
  if (event.httpMethod !== 'POST') {
    return json(405, { error: 'Method not allowed' })
  }

  if (!SUPABASE_URL || !SERVICE_ROLE_KEY) {
    return json(500, { error: 'Server is missing Supabase env vars' })
  }

  const authHeader = event.headers?.authorization || event.headers?.Authorization
  if (!authHeader?.startsWith('Bearer ')) {
    return json(401, { error: 'Missing bearer token' })
  }
  const token = authHeader.slice('Bearer '.length).trim()

  const client = createClient(SUPABASE_URL, SERVICE_ROLE_KEY, {
    auth: { persistSession: false, autoRefreshToken: false },
  })

  const { data: callerData, error: callerErr } = await client.auth.getUser(token)
  if (callerErr || !callerData?.user) {
    return json(401, { error: 'Invalid token' })
  }
  if (callerData.user.app_metadata?.role === 'pioniere') {
    return json(403, { error: 'Only admins can refresh the showcase' })
  }

  try {
    const result = await fetchAndUpload(client)
    return json(200, { ok: true, ...result })
  } catch (e) {
    console.error('[showcase-refresh] failed:', e)
    return json(500, { error: e.message || 'Refresh failed' })
  }
}
