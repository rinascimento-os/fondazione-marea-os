// Aggregates the public showcase data and writes a single JSON file to the
// `showcase` Supabase Storage bucket. Shared by the two Netlify functions that
// publish it: `showcase-snapshot` (daily) and `showcase-refresh` (admin button).
// Server-only: needs a service-role client.

const { aggregate, resolveLocationsViaNominatim } = require('./showcase-aggregate.js')

const BUCKET = 'showcase'
const OBJECT_PATH = 'stats.json'

async function fetchAndUpload(client) {
  const [
    { data: pionieri, error: pErr },
    { data: projects, error: prErr },
    { data: matches, error: mErr },
    { data: timeEntries, error: tErr },
    { data: skills, error: sErr },
    { data: pioniereSkills, error: psErr },
    { data: projectNeeds, error: pnErr },
  ] = await Promise.all([
    client.from('pionieri_public').select('id, full_name, location, origin, created_at'),
    client.from('projects').select('id, name, type, status'),
    client.from('matches').select('id, status, created_at, pioniere_id, project_need_id'),
    client.from('time_entries').select('id, hours, date'),
    client.from('skills').select('id, name, category'),
    client.from('pioniere_skills').select('skill_id, pioniere_id'),
    client.from('project_needs').select('id, skill_id, urgency, status, project_id'),
  ])
  const firstErr = pErr || prErr || mErr || tErr || sErr || psErr || pnErr
  if (firstErr) throw new Error(`DB read failed: ${firstErr.message}`)

  const allLocStrings = []
  ;(pionieri || []).forEach((p) => {
    if (p.location) allLocStrings.push(p.location)
    if (p.origin) allLocStrings.push(p.origin)
  })
  const runtimeCache = await resolveLocationsViaNominatim(allLocStrings, client)

  const payload = aggregate({
    pionieri, projects, matches, timeEntries, skills, pioniereSkills, projectNeeds,
  }, runtimeCache)

  const body = JSON.stringify(payload)
  const { error: uploadErr } = await client.storage
    .from(BUCKET)
    .upload(OBJECT_PATH, body, {
      upsert: true,
      contentType: 'application/json',
      cacheControl: '3600',
    })
  if (uploadErr) throw new Error(`Storage upload failed: ${uploadErr.message}`)

  return {
    updated_at: payload._generatedAt,
    bytes: body.length,
    pionieri: payload.totalPionieri,
    unmatched_locations: payload._unmatchedLocations?.length || 0,
  }
}

module.exports = { fetchAndUpload }
