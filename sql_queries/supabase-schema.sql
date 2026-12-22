-- Fondazione Marea — Time Bank Database Schema
-- Run this in the Supabase SQL Editor to set up all tables

-- ============================================================================
-- Helper functions (used by RLS policies below)
-- ============================================================================
-- is_admin(): returns true for authenticated users whose JWT app_metadata
-- does NOT mark them as a pioniere. Auth users created via the Supabase
-- dashboard have no app_metadata.role (so they're admins). Pioniere users
-- auto-provisioned by the provision-pioniere-auth Netlify function get
-- app_metadata.role = 'pioniere' (so they're not admins).
CREATE OR REPLACE FUNCTION is_admin()
  RETURNS boolean
  LANGUAGE sql
  STABLE
AS $$
  SELECT auth.jwt() IS NOT NULL
    AND (auth.jwt() -> 'app_metadata' ->> 'role') IS DISTINCT FROM 'pioniere';
$$;
GRANT EXECUTE ON FUNCTION is_admin() TO authenticated, anon, service_role;

-- current_pioniere_id(): resolves the calling user's pionieri.id by matching
-- auth.email() against pionieri.email. Used by pioniere_skills RLS to scope
-- writes to the caller's own row. SECURITY DEFINER so it can read pionieri
-- even though pionieri base SELECT is admin-only.
CREATE OR REPLACE FUNCTION current_pioniere_id()
  RETURNS uuid
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path = public, pg_temp
AS $$
  SELECT id FROM public.pionieri WHERE email = auth.email() LIMIT 1;
$$;
GRANT EXECUTE ON FUNCTION current_pioniere_id() TO authenticated, service_role;

-- 1. Pionieri (volunteer network)
CREATE TABLE IF NOT EXISTS pionieri (
  id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
  full_name text NOT NULL,
  email text,
  company text,
  role text,
  origin text,
  location text,
  gender text,
  bio text,
  availability text,
  linkedin_url text,
  avatar_url text,
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
ALTER TABLE pionieri ADD COLUMN IF NOT EXISTS linkedin_url text;
ALTER TABLE pionieri ADD COLUMN IF NOT EXISTS avatar_url text;

-- Defense-in-depth constraints. Wrapped in DO blocks for idempotency (so
-- re-running the schema doesn't error on existing constraints).
DO $$
BEGIN
  -- linkedin_url: reject anything that isn't http(s). Blocks javascript:
  -- and data: URLs that would otherwise XSS via href attributes.
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'pionieri_linkedin_url_scheme') THEN
    ALTER TABLE pionieri ADD CONSTRAINT pionieri_linkedin_url_scheme
      CHECK (linkedin_url IS NULL OR linkedin_url ~* '^https?://') NOT VALID;
  END IF;
  -- Length caps to prevent storage bloat / DoS via huge writes.
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'pionieri_full_name_len') THEN
    ALTER TABLE pionieri ADD CONSTRAINT pionieri_full_name_len
      CHECK (length(full_name) <= 200) NOT VALID;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'pionieri_bio_len') THEN
    ALTER TABLE pionieri ADD CONSTRAINT pionieri_bio_len
      CHECK (bio IS NULL OR length(bio) <= 4000) NOT VALID;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'pionieri_linkedin_url_len') THEN
    ALTER TABLE pionieri ADD CONSTRAINT pionieri_linkedin_url_len
      CHECK (linkedin_url IS NULL OR length(linkedin_url) <= 500) NOT VALID;
  END IF;
  -- avatar_url holds a PRIVATE storage object key (e.g. "<id>.webp"), not a
  -- URL — the app mints signed URLs at render time. Length cap only.
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'pionieri_avatar_url_len') THEN
    ALTER TABLE pionieri ADD CONSTRAINT pionieri_avatar_url_len
      CHECK (avatar_url IS NULL OR length(avatar_url) <= 1000) NOT VALID;
  END IF;
  -- Email uniqueness (partial — multiple NULLs allowed). Critical for
  -- current_pioniere_id() and update_my_profile() which key by email.
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'pionieri_email_unique') THEN
    CREATE UNIQUE INDEX pionieri_email_unique ON pionieri (email) WHERE email IS NOT NULL;
  END IF;
END $$;
ALTER TABLE pionieri ENABLE ROW LEVEL SECURITY;
-- Pionieri base table: admin-only. Non-admins read via pionieri_public view (defined below).
DROP POLICY IF EXISTS "Allow all for authenticated" ON pionieri;
DROP POLICY IF EXISTS "Admin full access pionieri" ON pionieri;
CREATE POLICY "Admin full access pionieri" ON pionieri FOR ALL TO authenticated USING (is_admin()) WITH CHECK (is_admin());

-- 2. Skills (competency taxonomy)
CREATE TABLE IF NOT EXISTS skills (
  id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
  name text NOT NULL UNIQUE,
  category text,
  keywords text  -- comma-separated keywords for CSV import matching
);
-- Backfill the UNIQUE(name) constraint for existing databases. Idempotent.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'skills_name_unique' OR conname = 'skills_name_key'
  ) THEN
    ALTER TABLE skills ADD CONSTRAINT skills_name_unique UNIQUE (name);
  END IF;
END $$;
ALTER TABLE skills ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Allow all for authenticated" ON skills;
DROP POLICY IF EXISTS "Read skills" ON skills;
DROP POLICY IF EXISTS "Admin write skills" ON skills;
CREATE POLICY "Read skills" ON skills FOR SELECT TO authenticated USING (true);
CREATE POLICY "Admin write skills" ON skills FOR INSERT TO authenticated WITH CHECK (is_admin());
CREATE POLICY "Admin update skills" ON skills FOR UPDATE TO authenticated USING (is_admin()) WITH CHECK (is_admin());
CREATE POLICY "Admin delete skills" ON skills FOR DELETE TO authenticated USING (is_admin());

-- 3. Pioniere-Skills join table
CREATE TABLE IF NOT EXISTS pioniere_skills (
  pioniere_id uuid REFERENCES pionieri(id) ON DELETE CASCADE,
  skill_id uuid REFERENCES skills(id) ON DELETE CASCADE,
  proficiency text,
  PRIMARY KEY (pioniere_id, skill_id)
);
ALTER TABLE pioniere_skills ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Allow all for authenticated" ON pioniere_skills;
DROP POLICY IF EXISTS "Read pioniere_skills" ON pioniere_skills;
DROP POLICY IF EXISTS "Admin or own pioniere_skills insert" ON pioniere_skills;
DROP POLICY IF EXISTS "Admin or own pioniere_skills update" ON pioniere_skills;
DROP POLICY IF EXISTS "Admin or own pioniere_skills delete" ON pioniere_skills;
CREATE POLICY "Read pioniere_skills" ON pioniere_skills FOR SELECT TO authenticated USING (true);
CREATE POLICY "Admin or own pioniere_skills insert" ON pioniere_skills
  FOR INSERT TO authenticated
  WITH CHECK (is_admin() OR pioniere_id = current_pioniere_id());
CREATE POLICY "Admin or own pioniere_skills update" ON pioniere_skills
  FOR UPDATE TO authenticated
  USING (is_admin() OR pioniere_id = current_pioniere_id())
  WITH CHECK (is_admin() OR pioniere_id = current_pioniere_id());
CREATE POLICY "Admin or own pioniere_skills delete" ON pioniere_skills
  FOR DELETE TO authenticated
  USING (is_admin() OR pioniere_id = current_pioniere_id());

-- 4. Projects (Onda projects + foundation needs)
CREATE TABLE IF NOT EXISTS projects (
  id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
  name text NOT NULL,
  description text,
  type text CHECK (type IN ('onda_project', 'foundation_need')),
  status text DEFAULT 'active' CHECK (status IN ('active', 'completed', 'paused')),
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
ALTER TABLE projects ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Allow all for authenticated" ON projects;
DROP POLICY IF EXISTS "Read projects" ON projects;
DROP POLICY IF EXISTS "Admin write projects" ON projects;
DROP POLICY IF EXISTS "Admin update projects" ON projects;
DROP POLICY IF EXISTS "Admin delete projects" ON projects;
CREATE POLICY "Read projects" ON projects FOR SELECT TO authenticated USING (true);
CREATE POLICY "Admin write projects" ON projects FOR INSERT TO authenticated WITH CHECK (is_admin());
CREATE POLICY "Admin update projects" ON projects FOR UPDATE TO authenticated USING (is_admin()) WITH CHECK (is_admin());
CREATE POLICY "Admin delete projects" ON projects FOR DELETE TO authenticated USING (is_admin());

-- 5. Project needs
CREATE TABLE IF NOT EXISTS project_needs (
  id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
  project_id uuid REFERENCES projects(id) ON DELETE CASCADE,
  skill_id uuid REFERENCES skills(id),
  description text,
  hours_needed integer,
  urgency text DEFAULT 'medium' CHECK (urgency IN ('high', 'medium', 'low')),
  status text DEFAULT 'open' CHECK (status IN ('open', 'matched', 'fulfilled')),
  created_at timestamptz DEFAULT now()
);
ALTER TABLE project_needs ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Allow all for authenticated" ON project_needs;
DROP POLICY IF EXISTS "Read project_needs" ON project_needs;
DROP POLICY IF EXISTS "Admin write project_needs" ON project_needs;
DROP POLICY IF EXISTS "Admin update project_needs" ON project_needs;
DROP POLICY IF EXISTS "Admin delete project_needs" ON project_needs;
CREATE POLICY "Read project_needs" ON project_needs FOR SELECT TO authenticated USING (true);
CREATE POLICY "Admin write project_needs" ON project_needs FOR INSERT TO authenticated WITH CHECK (is_admin());
CREATE POLICY "Admin update project_needs" ON project_needs FOR UPDATE TO authenticated USING (is_admin()) WITH CHECK (is_admin());
CREATE POLICY "Admin delete project_needs" ON project_needs FOR DELETE TO authenticated USING (is_admin());

-- 6. Matches (admin-created pairings)
CREATE TABLE IF NOT EXISTS matches (
  id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
  pioniere_id uuid REFERENCES pionieri(id),
  project_need_id uuid REFERENCES project_needs(id),
  status text DEFAULT 'proposed' CHECK (status IN ('proposed', 'confirmed', 'active', 'completed')),
  notes text,
  created_at timestamptz DEFAULT now()
);
ALTER TABLE matches ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Allow all for authenticated" ON matches;
DROP POLICY IF EXISTS "Read matches" ON matches;
DROP POLICY IF EXISTS "Admin write matches" ON matches;
DROP POLICY IF EXISTS "Admin update matches" ON matches;
DROP POLICY IF EXISTS "Admin delete matches" ON matches;
CREATE POLICY "Read matches" ON matches FOR SELECT TO authenticated USING (true);
CREATE POLICY "Admin write matches" ON matches FOR INSERT TO authenticated WITH CHECK (is_admin());
CREATE POLICY "Admin update matches" ON matches FOR UPDATE TO authenticated USING (is_admin()) WITH CHECK (is_admin());
CREATE POLICY "Admin delete matches" ON matches FOR DELETE TO authenticated USING (is_admin());

-- 7. Time entries (hours tracking ledger)
CREATE TABLE IF NOT EXISTS time_entries (
  id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
  match_id uuid REFERENCES matches(id),
  hours decimal NOT NULL,
  date date NOT NULL,
  description text,
  created_at timestamptz DEFAULT now()
);
ALTER TABLE time_entries ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Allow all for authenticated" ON time_entries;
DROP POLICY IF EXISTS "Read time_entries" ON time_entries;
DROP POLICY IF EXISTS "Admin write time_entries" ON time_entries;
DROP POLICY IF EXISTS "Admin update time_entries" ON time_entries;
DROP POLICY IF EXISTS "Admin delete time_entries" ON time_entries;
CREATE POLICY "Read time_entries" ON time_entries FOR SELECT TO authenticated USING (true);
CREATE POLICY "Admin write time_entries" ON time_entries FOR INSERT TO authenticated WITH CHECK (is_admin());
CREATE POLICY "Admin update time_entries" ON time_entries FOR UPDATE TO authenticated USING (is_admin()) WITH CHECK (is_admin());
CREATE POLICY "Admin delete time_entries" ON time_entries FOR DELETE TO authenticated USING (is_admin());

-- 8. Geocoding cache (shared across admins; populated on demand from Nominatim)
CREATE TABLE IF NOT EXISTS location_cache (
  query text PRIMARY KEY,                       -- lowercase, trimmed
  lat real NOT NULL,
  lng real NOT NULL,
  source text NOT NULL DEFAULT 'nominatim',
  resolved_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE location_cache ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Allow all for authenticated" ON location_cache;
DROP POLICY IF EXISTS "Read location_cache" ON location_cache;
DROP POLICY IF EXISTS "Authenticated write location_cache" ON location_cache;
CREATE POLICY "Read location_cache" ON location_cache FOR SELECT TO authenticated USING (true);
-- Geocoding cache is shared/append-only; any authenticated user (pioniere or admin) can populate it
-- when the showcase renders for them. Cache entries are not sensitive (just place name → lat/lng).
CREATE POLICY "Authenticated write location_cache" ON location_cache FOR INSERT TO authenticated WITH CHECK (true);

-- ============================================================================
-- Pioniere-facing view + RPC (defense in depth: non-admins never touch base table)
-- ============================================================================
-- pionieri_public: same columns as pionieri minus email. Owned by postgres
-- (superuser, bypassrls), so authenticated callers can SELECT regardless of
-- the admin-only RLS on the base table.
DROP VIEW IF EXISTS pionieri_public;
CREATE VIEW pionieri_public AS
SELECT id, full_name, company, role, origin, location, gender, bio, availability, linkedin_url, created_at, updated_at, avatar_url
FROM pionieri;
GRANT SELECT ON pionieri_public TO authenticated, service_role;
-- Defense in depth: views in `public` created before Oct 30 2026 are auto-
-- accessible to all roles via PostgREST regardless of explicit GRANTs. Revoke
-- anon explicitly so the view never leaks profile fields publicly.
REVOKE SELECT ON pionieri_public FROM anon;

-- update_my_profile: only path for a pioniere to edit their own profile.
-- Restricted to a curated allowlist of columns (excludes email — would break
-- login — plus origin and gender, which are admin-curated). Looks up the
-- caller by auth.email() so they can't impersonate someone else.
DROP FUNCTION IF EXISTS update_my_profile(text, text);
DROP FUNCTION IF EXISTS update_my_profile(text, text, text, text, text, text, text);
DROP FUNCTION IF EXISTS update_my_profile(text, text, text, text, text, text, text, text);
CREATE OR REPLACE FUNCTION update_my_profile(
  _full_name text,
  _company text,
  _role text,
  _location text,
  _availability text,
  _bio text,
  _linkedin_url text,
  _avatar_url text DEFAULT NULL
)
  RETURNS pionieri_public
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = public, pg_temp
AS $$
DECLARE
  result pionieri_public;
BEGIN
  IF auth.email() IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;
  IF _full_name IS NULL OR length(trim(_full_name)) = 0 THEN
    RAISE EXCEPTION 'full_name is required';
  END IF;
  IF length(_full_name) > 200 THEN
    RAISE EXCEPTION 'full_name too long (max 200 chars)';
  END IF;
  IF _bio IS NOT NULL AND length(_bio) > 4000 THEN
    RAISE EXCEPTION 'bio too long (max 4000 chars)';
  END IF;
  IF _linkedin_url IS NOT NULL THEN
    IF length(_linkedin_url) > 500 THEN
      RAISE EXCEPTION 'linkedin_url too long (max 500 chars)';
    END IF;
    IF _linkedin_url !~* '^https?://' THEN
      RAISE EXCEPTION 'linkedin_url must start with http:// or https://';
    END IF;
  END IF;
  -- avatar_url must be a bare storage object key (e.g. "<id>.webp"): no path
  -- separators, scheme, or traversal.
  IF _avatar_url IS NOT NULL THEN
    IF length(_avatar_url) > 1000 THEN
      RAISE EXCEPTION 'avatar_url too long';
    END IF;
    IF _avatar_url ~ '[/:]' OR _avatar_url ~ '\.\.' THEN
      RAISE EXCEPTION 'avatar_url must be a bare object key';
    END IF;
  END IF;

  UPDATE public.pionieri
  SET full_name = _full_name,
      company = _company,
      role = _role,
      location = _location,
      availability = _availability,
      bio = _bio,
      linkedin_url = _linkedin_url,
      avatar_url = _avatar_url,
      updated_at = now()
  WHERE email = auth.email();

  SELECT * INTO result FROM public.pionieri_public WHERE id = current_pioniere_id();
  RETURN result;
END;
$$;
GRANT EXECUTE ON FUNCTION update_my_profile(text, text, text, text, text, text, text, text) TO authenticated;

-- ============================================================================
-- Explicit Data API grants (required for tables created after Oct 30 2026)
-- ============================================================================
GRANT SELECT, INSERT, UPDATE, DELETE ON pionieri TO authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON skills TO authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON pioniere_skills TO authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON projects TO authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON project_needs TO authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON matches TO authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON time_entries TO authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON location_cache TO authenticated, service_role;

-- ============================================================================
-- Storage bucket for the public showcase snapshot (`#/vetrina` page)
-- ============================================================================
-- The vetrina page is publicly reachable and fetches a single static JSON file
-- aggregated daily by the `showcase-snapshot` Netlify function. Writes are
-- service-role-only (function uses the service role key); reads are public.
INSERT INTO storage.buckets (id, name, public)
VALUES ('showcase', 'showcase', true)
ON CONFLICT (id) DO UPDATE SET public = true;

DROP POLICY IF EXISTS "Public read showcase bucket" ON storage.objects;
CREATE POLICY "Public read showcase bucket"
  ON storage.objects FOR SELECT
  TO anon, authenticated
  USING (bucket_id = 'showcase');

-- ============================================================================
-- Storage bucket for pioniere profile photos (`avatars`) — PRIVATE
-- ============================================================================
-- Backfilled from the public foundation website by
-- scripts/backfill-pioniere-avatars.js (service-role). The bucket is private:
-- pionieri.avatar_url stores the bare object key and the app mints short-lived
-- signed URLs at render time (src/utils/avatar.js). Reads are authenticated-only;
-- a pioniere may write only their own "<id>.<ext>" object, admins any.
INSERT INTO storage.buckets (id, name, public)
VALUES ('avatars', 'avatars', false)
ON CONFLICT (id) DO UPDATE SET public = false;

DROP POLICY IF EXISTS "Public read avatars bucket" ON storage.objects;
DROP POLICY IF EXISTS "Auth read avatars bucket" ON storage.objects;
CREATE POLICY "Auth read avatars bucket"
  ON storage.objects FOR SELECT
  TO authenticated
  USING (bucket_id = 'avatars');

DROP POLICY IF EXISTS "Own avatar insert" ON storage.objects;
DROP POLICY IF EXISTS "Own avatar update" ON storage.objects;
DROP POLICY IF EXISTS "Own avatar delete" ON storage.objects;
CREATE POLICY "Own avatar insert"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'avatars'
    AND (is_admin() OR split_part(name, '.', 1) = current_pioniere_id()::text));
CREATE POLICY "Own avatar update"
  ON storage.objects FOR UPDATE TO authenticated
  USING (bucket_id = 'avatars'
    AND (is_admin() OR split_part(name, '.', 1) = current_pioniere_id()::text))
  WITH CHECK (bucket_id = 'avatars'
    AND (is_admin() OR split_part(name, '.', 1) = current_pioniere_id()::text));
CREATE POLICY "Own avatar delete"
  ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'avatars'
    AND (is_admin() OR split_part(name, '.', 1) = current_pioniere_id()::text));

-- Seed skill taxonomy v2 (46 skills) — see supabase-migration-skills-v2.sql for full details
INSERT INTO skills (name, category, keywords) VALUES
  -- Strategia & Leadership
  ('Strategia Aziendale', 'Strategia & Leadership', 'strateg, business model, revenue model, piano industrial, modello di business, business plan, corporate develop, chief strategy, sviluppo strategico, pianificazione strategica, strategy, head of innovation, innovation lead'),
  ('Imprenditorialità & Startup', 'Strategia & Leadership', 'founder, fondator, fondatrice, co-founder, cofoundat, imprendit, startup, ceo, chief executive officer, titolare, proprietario, owner, ditta individuale, amministrator, legale rappresentante, socio fondatore, socio unico, socio amministrator'),
  ('Leadership & Governance', 'Strategia & Leadership', 'presidente, direttore, direttrice, dirigent, board member, membro cda, managing director, vice president, vp, prorettore, segretario general, consiglier, chairman, general manager, country representative, managing partner, equity partner, senior director, director, cdbo, consiglio direttivo, capo programma, responsabile d'),
  ('Innovazione Sociale & Terzo Settore', 'Strategia & Leadership', 'impresa sociale, cooperativa sociale, cooperativa, terzo settore, non profit, nonprofit, no profit, società benefit, impatto sociale, social enterprise, social innovation, social impact, ets, aps, onlus'),
  -- Business & Mercato
  ('Business Development', 'Business & Mercato', 'business develop, growth, go-to-market, sviluppo commerciale, business developer, new business, espansione, sviluppo business, partnership develop, market development'),
  ('Sales & Key Account', 'Business & Mercato', 'sales, vendite, account manager, account executive, key account, commerciale, direttore commerciale, responsabile commerciale, head of sales, sales manager, sales executive, responsabile vendite, territorial manager, senior account'),
  ('Marketing Digitale', 'Business & Mercato', 'marketing, digital market, performance market, seo, sem, growth hack, advertising, cmo, chief marketing, head of marketing, responsabile marketing, campaign, inbound, lead generation'),
  ('Branding & Storytelling', 'Business & Mercato', 'brand, branding, storytelling, brand identity, brand manager, creative director, direttore creativo, narrazione, corporate identity, identità visiva'),
  ('Analisi di Mercato', 'Business & Mercato', 'analisi di mercato, market research, market analy, competitor, benchmarking, ricerca di mercato, analisi target, profilazione, market intelligence'),
  -- Comunicazione & Media
  ('Relazioni Pubbliche & Comunicazione', 'Comunicazione & Media', 'comunicazion, communication, relazioni pubbliche, public relation, media relation, press, ufficio stampa, corporate communication, head of communication, responsabile comunicazione, portavoce'),
  ('Social Media Management', 'Comunicazione & Media', 'social media, content creator, social network, social media manager, social media strategist, content manager, content marketing, influencer'),
  ('Giornalismo & Editoria', 'Comunicazione & Media', 'giornalis, journalist, editor, editoria, redazion, stampa, scrittore, scrittrice, direttore responsabile, reporter, publisher, editor in chief, magazine, rivista, cronista, piano editoriale'),
  -- Finanza
  ('Finanza & Investimenti', 'Finanza', 'finanz, financial, investment, investor, venture capital, private equity, asset manage, portfolio, chief investment, investiment, angel investor, business angel, sgr, venture, m&a, merger, acquisition, fondi, capital market'),
  ('Fundraising & Crowdfunding', 'Finanza', 'fundraising, raccolta fondi, crowdfunding, donazion, bando, bandi, grant, campagna raccolta, filantropia, donor'),
  ('Contabilità & Controllo Gestione', 'Finanza', 'contabil, commercialista, revisore, controllo di gestione, bilancio, fiscale, tributar, ragionier, cfo, chief financial, fractional cfo, financial controller, gestione crediti, accounting'),
  ('Banking & Servizi Finanziari', 'Finanza', 'banca, bank, credit risk, lending, risparmio, wealth manage, finanziaria, fintech, assicurazion, insurance, credito'),
  -- Legale
  ('Diritto Societario & Commerciale', 'Legale', 'avvocat, lawyer, legale, diritto, notaio, studio legale, attorney, giurist, legal, associate lawyer, senior lawyer, trainee lawyer, counsel, senior associate'),
  ('Diritto Internazionale & Regolamentazione', 'Legale', 'diritto internazionale, international law, diritto europeo, regulatory, compliance, regolament, data protection, gdpr, normativ, eu law, european law, conduct risk'),
  ('Proprietà Intellettuale', 'Legale', 'proprietà intellettuale, intellectual property, brevett, patent, marchi, trademark, design attorney, copyright'),
  -- Tecnologia
  ('Software Engineering', 'Tecnologia', 'software, developer, sviluppat, programmat, engineering lead, full-stack, fullstack, frontend, backend, web develop, mobile develop, app develop, cto, chief technology, chief software, devops, saas, coding, coder, ict, it manager, director of engineering, software engineer, solution architect, cio, chief information'),
  ('Data Science & AI', 'Tecnologia', 'data scien, machine learning, intelligenza artificiale, artificial intelligence, algorithm, deep learning, analytics, data analy, big data, deepmind, deep mind, neural, research scientist, computer vision, nlp, product data analyst'),
  ('Product & UX Design', 'Tecnologia', 'product design, ux design, user experience, ui design, user interface, usabilità, product manager, service design, experience design, interaction design, product designer, accessib'),
  ('Cybersecurity & Data Protection', 'Tecnologia', 'cybersecurity, cyber security, sicurezza informatica, information security, infosec, data protection officer, cyber, security analyst'),
  -- Organizzazione
  ('Project Management', 'Organizzazione', 'project manag, gestione progett, program manager, project leader, project director, pmo, rendicontazione, pianificazione, capo progetto, coordinat, transformation project'),
  ('Operations & Logistica', 'Organizzazione', 'operations, operativ, logistic, supply chain, coo, chief operating, direttore operativo, head of operations, operations manager, gestione operativa, facility, customer experience'),
  ('Risorse Umane & Talent', 'Organizzazione', 'risorse umane, human resource, recruiting, talent, hr manager, people & culture, career coach, leadership development, talent manager, head of people, welfare, employer branding, personale'),
  ('Event Management', 'Organizzazione', 'event, eventi, organizzazione eventi, fiera, conferenza, convegno, congress, venue, cultural manager, spettacol, festival'),
  -- Consulenza
  ('Management Consulting', 'Consulenza', 'consulen, consultant, consulting, advisory, advisor, esperto, expert, freelance, freelancer, libero professionista, fractional, senior manager, manager, partner, socio'),
  ('Export & Internazionalizzazione', 'Consulenza', 'export, internazional, international trade, commercio estero, mercati esteri, cross-border, import-export, global market, international business'),
  -- Design & Creatività
  ('Design & Architettura', 'Design & Creatività', 'design, architett, grafico, grafica, graphic, art director, visual, illustrat, interior design, progettazione, designer, architettura, urbanis'),
  ('Produzione Video & Fotografia', 'Design & Creatività', 'video, film, videomaker, regista, cinema, audiovisiv, fotograf, photo, produzione video, filmmaker, documentar, visual content'),
  -- Impatto & Fondazione
  ('Filantropia & Donor Relations', 'Impatto & Fondazione', 'filantropia, philanthropy, donor, donator, giving, charity, beneficenza, mecenatismo, major gift, fondazione'),
  ('Sostenibilità & ESG', 'Impatto & Fondazione', 'esg, sostenibil, sustainability, csr, corporate social, b corp, sviluppo sostenibile, economia circolare, circular economy, impatto ambientale, responsible, environmental, circular'),
  ('Community Building & Reti', 'Impatto & Fondazione', 'community, rete, network, partnership, associazion, facilitator, facilitatrice, community building, stakeholder, membership, aggreg'),
  -- Formazione & Ricerca
  ('Accademia & Ricerca', 'Formazione & Ricerca', 'professore, professoressa, ricercat, universit, accademi, docente, cattedra, dipartimento, ateneo, scholar, ordinario, tenure, laboratorio, academy'),
  ('Formazione & Educazione', 'Formazione & Ricerca', 'formazione, educazione, education, didattica, capacity building, mentoring, coaching, training, insegnante, scuola, teach, tutor, learning, scolastic'),
  -- Policy & Istituzioni
  ('Relazioni Istituzionali & Policy', 'Policy & Istituzioni', 'policy, istituzional, government relation, public affairs, pubblica amministrazione, commissione europea, parlamento, ministero, console, affari esteri, commissioner, funzionario, consigliere comunale'),
  ('Cooperazione Internazionale', 'Policy & Istituzioni', 'cooperazione internazionale, international cooperation, international development, ong, ngo, humanitarian, resettlement, nazioni unite, united nations, defence, nato, development cooperation, peacebuilding'),
  -- Settoriali
  ('Food & Agricoltura', 'Settoriale', 'agricol, agronom, agrifood, agri-food, food, alimentar, azienda agricola, vino, wine, olio, dolceria, pasticceria, gastronom, caffè, caffé, ristoran, chef, enogastronom, biologico, filiera'),
  ('Turismo & Hospitality', 'Settoriale', 'turismo, tourism, hospitality, hotel, albergo, travel, ricettiv, accoglienza, booking, tour operator, wonderful italy, destination, b&b'),
  ('Sanità & Pharma', 'Settoriale', 'medic, sanità, health, pharma, farmac, ospedale, clinical, biotech, biomedi, oncolog, immunolog, physician, medical device, regulatory affairs, diagnostica, terapeutic, sanitari'),
  ('Energia & Ambiente', 'Settoriale', 'energ, ambiente, environmental, transizione energetica, rinnovabil, renewable, clima, climate, green, carbon, bio fuel, cleantech, fotovoltaic, eolico, power, elettric'),
  ('Real Estate & Rigenerazione Urbana', 'Settoriale', 'real estate, immobiliar, rigenerazione urbana, urban, edili, costruzion, property, urban design, urban regeneration, edilizia, cantiere, ingegneria civile'),
  ('Manifattura & Ingegneria', 'Settoriale', 'ingegner, manifattur, produzione industriale, industriale, manufacturing, fabbrica, quality assurance, production engineer, meccanica, meccanico, impianti, technical manager, direttore tecnico, rov, ingegneria'),
  ('Moda, Lusso & Retail', 'Settoriale', 'moda, fashion, lusso, luxury, retail, abbigliamento, tessile, boutique, vintage, e-commerce, ecommerce'),
  ('Grant Making & Progettazione Europea', 'Settoriale', 'grant making, progettazione europea, eu funding, fondi europei, europrogettazione, bandi europei, horizon, interreg, finanziamenti europei')
ON CONFLICT (name) DO NOTHING;
