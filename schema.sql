-- =====================================================================
--  NETFLIX DATA ANALYSIS & RECOMMENDATION SYSTEM
--  File 1 of 3 : schema.sql
--  Target      : PostgreSQL 15+ (Supabase) - no superuser needed
--  Course      : DBMS (1BCS303) Mini Project
-- =====================================================================
--  RUN ORDER
--    1. Run this whole file in the Supabase SQL Editor (safe to re-run).
--    2. Load netflix_titles.csv into netflix_raw   (see SECTION 4).
--    3. Run:  SELECT * FROM migrate_netflix_raw();  (see SECTION 5).
--    4. Only AFTER migration, run views_triggers_assertions.sql
--       (so audit triggers do not log the 8,807-row bulk load).
--
--  CONTENTS
--    SECTION 1  Staging table (netflix_raw)
--    SECTION 2  The 14 normalised tables (PK / FK / CHECK / UNIQUE)
--    SECTION 3  Indexes, Row Level Security, legacy compatibility view
--    SECTION 4  How to load the CSV
--    SECTION 5  Migration function (netflix_raw -> normalised tables)
--    SECTION 6  Optional reset script (commented out)
-- =====================================================================


-- =====================================================================
-- SECTION 1 : STAGING TABLE
-- All columns are TEXT so the CSV import can never fail on dirty data.
-- Column order matches netflix_titles.csv exactly (the CSV header says
-- "cast"; the original repo calls it "casts" - we keep "casts").
-- =====================================================================
CREATE TABLE IF NOT EXISTS netflix_raw (
    show_id       TEXT,
    type          TEXT,
    title         TEXT,
    director      TEXT,
    casts         TEXT,
    country       TEXT,
    date_added    TEXT,
    release_year  TEXT,
    rating        TEXT,
    duration      TEXT,
    listed_in     TEXT,
    description   TEXT
);


-- =====================================================================
-- SECTION 2 : NORMALISED TABLES (14)
-- Constraints are explicitly named so that error messages (and the
-- Flask error handler) can report exactly which rule was violated.
-- =====================================================================

-- 1. MATURITY_RATINGS : lookup table (removes rating -> min_age
--    transitive dependency from SHOWS, giving 3NF)
CREATE TABLE IF NOT EXISTS maturity_ratings (
    rating_code  VARCHAR(10)  CONSTRAINT pk_maturity_ratings PRIMARY KEY,
    min_age      SMALLINT,                      -- NULL = unrated (NR / UR)
    description  VARCHAR(100) NOT NULL,
    CONSTRAINT chk_maturity_min_age CHECK (min_age BETWEEN 0 AND 18)
);

-- 2. SHOWS : one row per title. MOVIE and TV_SHOW specialisation is
--    mapped to a single table with a discriminator column (type).
CREATE TABLE IF NOT EXISTS shows (
    show_id           VARCHAR(10)  CONSTRAINT pk_shows PRIMARY KEY,
    type              VARCHAR(10)  NOT NULL,
    title             VARCHAR(250) NOT NULL,
    release_year      SMALLINT     NOT NULL,
    date_added        DATE,                      -- NULL for 10 source rows
    rating_code       VARCHAR(10),               -- NULL for 7 source rows
    duration_minutes  SMALLINT,                  -- Movies only
    seasons           SMALLINT,                  -- TV Shows only
    description       TEXT,
    created_at        TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at        TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT fk_shows_rating
        FOREIGN KEY (rating_code) REFERENCES maturity_ratings (rating_code)
        ON UPDATE CASCADE ON DELETE RESTRICT,

    CONSTRAINT chk_shows_type         CHECK (type IN ('Movie', 'TV Show')),
    CONSTRAINT chk_shows_release_year CHECK (release_year >= 1900),
    CONSTRAINT chk_shows_duration     CHECK (duration_minutes > 0),
    CONSTRAINT chk_shows_seasons      CHECK (seasons > 0),
    -- Specialisation rule: a Movie has no seasons, a TV Show has no
    -- duration in minutes.
    CONSTRAINT chk_shows_type_consistency CHECK (
           (type = 'Movie'   AND seasons IS NULL)
        OR (type = 'TV Show' AND duration_minutes IS NULL)
    )
    -- Upper bound on release_year (<= current year + 1) is enforced by a
    -- trigger in views_triggers_assertions.sql, because CHECK constraints
    -- must use immutable expressions (now()/CURRENT_DATE are not).
);

-- 3-6. ENTITY TABLES (multi-valued attributes of the flat table)
CREATE TABLE IF NOT EXISTS directors (
    director_id    INT GENERATED ALWAYS AS IDENTITY CONSTRAINT pk_directors PRIMARY KEY,
    director_name  VARCHAR(250) NOT NULL CONSTRAINT uq_directors_name UNIQUE
);

CREATE TABLE IF NOT EXISTS cast_members (
    cast_id    INT GENERATED ALWAYS AS IDENTITY CONSTRAINT pk_cast_members PRIMARY KEY,
    cast_name  VARCHAR(250) NOT NULL CONSTRAINT uq_cast_members_name UNIQUE
);

CREATE TABLE IF NOT EXISTS genres (
    genre_id    INT GENERATED ALWAYS AS IDENTITY CONSTRAINT pk_genres PRIMARY KEY,
    genre_name  VARCHAR(100) NOT NULL CONSTRAINT uq_genres_name UNIQUE
);

CREATE TABLE IF NOT EXISTS countries (
    country_id    INT GENERATED ALWAYS AS IDENTITY CONSTRAINT pk_countries PRIMARY KEY,
    country_name  VARCHAR(100) NOT NULL CONSTRAINT uq_countries_name UNIQUE
);

-- 7-10. JUNCTION TABLES (M:N relationships)
-- Deleting a show removes its links; a director / actor / genre / country
-- that still has shows cannot be deleted (RESTRICT).
CREATE TABLE IF NOT EXISTS show_directors (
    show_id      VARCHAR(10) NOT NULL,
    director_id  INT         NOT NULL,
    CONSTRAINT pk_show_directors PRIMARY KEY (show_id, director_id),
    CONSTRAINT fk_sd_show     FOREIGN KEY (show_id)     REFERENCES shows (show_id)
        ON UPDATE CASCADE ON DELETE CASCADE,
    CONSTRAINT fk_sd_director FOREIGN KEY (director_id) REFERENCES directors (director_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
);

CREATE TABLE IF NOT EXISTS show_cast (
    show_id  VARCHAR(10) NOT NULL,
    cast_id  INT         NOT NULL,
    CONSTRAINT pk_show_cast PRIMARY KEY (show_id, cast_id),
    CONSTRAINT fk_sc_show FOREIGN KEY (show_id) REFERENCES shows (show_id)
        ON UPDATE CASCADE ON DELETE CASCADE,
    CONSTRAINT fk_sc_cast FOREIGN KEY (cast_id) REFERENCES cast_members (cast_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
);

CREATE TABLE IF NOT EXISTS show_genres (
    show_id   VARCHAR(10) NOT NULL,
    genre_id  INT         NOT NULL,
    CONSTRAINT pk_show_genres PRIMARY KEY (show_id, genre_id),
    CONSTRAINT fk_sg_show  FOREIGN KEY (show_id)  REFERENCES shows (show_id)
        ON UPDATE CASCADE ON DELETE CASCADE,
    CONSTRAINT fk_sg_genre FOREIGN KEY (genre_id) REFERENCES genres (genre_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
);

CREATE TABLE IF NOT EXISTS show_countries (
    show_id     VARCHAR(10) NOT NULL,
    country_id  INT         NOT NULL,
    CONSTRAINT pk_show_countries PRIMARY KEY (show_id, country_id),
    CONSTRAINT fk_sco_show    FOREIGN KEY (show_id)    REFERENCES shows (show_id)
        ON UPDATE CASCADE ON DELETE CASCADE,
    CONSTRAINT fk_sco_country FOREIGN KEY (country_id) REFERENCES countries (country_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
);

-- 11. USERS : SYNTHETIC data (the Netflix CSV contains no viewer data).
--     Passwords are stored hashed (werkzeug) by the Flask app, never plain.
CREATE TABLE IF NOT EXISTS users (
    user_id        INT GENERATED ALWAYS AS IDENTITY CONSTRAINT pk_users PRIMARY KEY,
    username       VARCHAR(50)  NOT NULL CONSTRAINT uq_users_username UNIQUE,
    email          VARCHAR(150) NOT NULL CONSTRAINT uq_users_email UNIQUE,
    password_hash  VARCHAR(255) NOT NULL,
    role           VARCHAR(10)  NOT NULL DEFAULT 'viewer',
    date_of_birth  DATE,
    country_id     INT,
    created_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
    CONSTRAINT chk_users_role  CHECK (role IN ('admin', 'viewer')),
    CONSTRAINT chk_users_email CHECK (email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'),
    CONSTRAINT fk_users_country FOREIGN KEY (country_id) REFERENCES countries (country_id)
        ON UPDATE CASCADE ON DELETE SET NULL
);

-- 12. USER_RATINGS : relationship USER rates SHOW (M:N with attributes).
--     One rating per user per show (composite PK).
CREATE TABLE IF NOT EXISTS user_ratings (
    user_id   INT         NOT NULL,
    show_id   VARCHAR(10) NOT NULL,
    rating    SMALLINT    NOT NULL,
    review    VARCHAR(500),
    rated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT pk_user_ratings PRIMARY KEY (user_id, show_id),
    CONSTRAINT chk_user_ratings_rating CHECK (rating BETWEEN 1 AND 5),
    CONSTRAINT fk_ur_user FOREIGN KEY (user_id) REFERENCES users (user_id)
        ON UPDATE CASCADE ON DELETE CASCADE,
    CONSTRAINT fk_ur_show FOREIGN KEY (show_id) REFERENCES shows (show_id)
        ON UPDATE CASCADE ON DELETE CASCADE
);

-- 13. USER_RECOMMENDATIONS : intentional cache of generated recommendations
--     (the only deliberately derived table; see report section 4.4).
CREATE TABLE IF NOT EXISTS user_recommendations (
    user_id       INT          NOT NULL,
    show_id       VARCHAR(10)  NOT NULL,
    score         NUMERIC(4,2) NOT NULL,
    reason        VARCHAR(200),
    generated_at  TIMESTAMPTZ  NOT NULL DEFAULT now(),
    CONSTRAINT pk_user_recommendations PRIMARY KEY (user_id, show_id),
    CONSTRAINT chk_user_rec_score CHECK (score BETWEEN 0 AND 5),
    CONSTRAINT fk_urec_user FOREIGN KEY (user_id) REFERENCES users (user_id)
        ON UPDATE CASCADE ON DELETE CASCADE,
    CONSTRAINT fk_urec_show FOREIGN KEY (show_id) REFERENCES shows (show_id)
        ON UPDATE CASCADE ON DELETE CASCADE
);

-- 14. AUDIT_LOG : generic change log filled by triggers. Deliberately has
--     NO foreign keys, so audit rows survive deletion of the rows they
--     describe.
CREATE TABLE IF NOT EXISTS audit_log (
    audit_id    BIGINT GENERATED ALWAYS AS IDENTITY CONSTRAINT pk_audit_log PRIMARY KEY,
    table_name  VARCHAR(50)  NOT NULL,
    operation   VARCHAR(6)   NOT NULL,
    row_key     VARCHAR(100),
    old_data    JSONB,
    new_data    JSONB,
    changed_by  TEXT         NOT NULL DEFAULT current_user,
    changed_at  TIMESTAMPTZ  NOT NULL DEFAULT now(),
    CONSTRAINT chk_audit_operation CHECK (operation IN ('INSERT', 'UPDATE', 'DELETE')),
    CONSTRAINT chk_audit_payload CHECK (
           (operation = 'INSERT' AND old_data IS NULL     AND new_data IS NOT NULL)
        OR (operation = 'DELETE' AND old_data IS NOT NULL AND new_data IS NULL)
        OR (operation = 'UPDATE' AND old_data IS NOT NULL AND new_data IS NOT NULL)
    )
);


-- =====================================================================
-- SECTION 3 : INDEXES, ROW LEVEL SECURITY, LEGACY VIEW
-- PK and UNIQUE constraints already create their own indexes. These
-- cover foreign-key columns not leading a PK, plus common filters.
-- =====================================================================
CREATE INDEX IF NOT EXISTS idx_shows_type          ON shows (type);
CREATE INDEX IF NOT EXISTS idx_shows_release_year  ON shows (release_year);
CREATE INDEX IF NOT EXISTS idx_shows_date_added    ON shows (date_added);
CREATE INDEX IF NOT EXISTS idx_shows_rating_code   ON shows (rating_code);

CREATE INDEX IF NOT EXISTS idx_show_directors_dir  ON show_directors (director_id);
CREATE INDEX IF NOT EXISTS idx_show_cast_cast      ON show_cast (cast_id);
CREATE INDEX IF NOT EXISTS idx_show_genres_genre   ON show_genres (genre_id);
CREATE INDEX IF NOT EXISTS idx_show_countries_ctry ON show_countries (country_id);

CREATE INDEX IF NOT EXISTS idx_users_country       ON users (country_id);
CREATE INDEX IF NOT EXISTS idx_user_ratings_show   ON user_ratings (show_id);
CREATE INDEX IF NOT EXISTS idx_user_rec_show       ON user_recommendations (show_id);
CREATE INDEX IF NOT EXISTS idx_audit_table_time    ON audit_log (table_name, changed_at);

-- Supabase exposes every table in the public schema through its REST API.
-- Enabling RLS with no policies blocks anonymous/authenticated API access.
-- The Flask app connects directly as the postgres role, which bypasses RLS.
ALTER TABLE netflix_raw           ENABLE ROW LEVEL SECURITY;
ALTER TABLE maturity_ratings      ENABLE ROW LEVEL SECURITY;
ALTER TABLE shows                 ENABLE ROW LEVEL SECURITY;
ALTER TABLE directors             ENABLE ROW LEVEL SECURITY;
ALTER TABLE cast_members          ENABLE ROW LEVEL SECURITY;
ALTER TABLE genres                ENABLE ROW LEVEL SECURITY;
ALTER TABLE countries             ENABLE ROW LEVEL SECURITY;
ALTER TABLE show_directors        ENABLE ROW LEVEL SECURITY;
ALTER TABLE show_cast             ENABLE ROW LEVEL SECURITY;
ALTER TABLE show_genres           ENABLE ROW LEVEL SECURITY;
ALTER TABLE show_countries        ENABLE ROW LEVEL SECURITY;
ALTER TABLE users                 ENABLE ROW LEVEL SECURITY;
ALTER TABLE user_ratings          ENABLE ROW LEVEL SECURITY;
ALTER TABLE user_recommendations  ENABLE ROW LEVEL SECURITY;
ALTER TABLE audit_log             ENABLE ROW LEVEL SECURITY;

-- LEGACY COMPATIBILITY VIEW
-- Re-creates the original flat "netflix" table (same name, same column
-- names and types as the najirh/netflix_sql_project Schemas.sql) on top of
-- netflix_raw, so the 15 ORIGINAL queries run UNCHANGED for the
-- "Legacy vs Fixed" comparison. Blank cells become NULL.
-- security_invoker makes the view obey the caller's RLS (PostgreSQL 15+).
CREATE OR REPLACE VIEW netflix WITH (security_invoker = true) AS
SELECT
    NULLIF(TRIM(show_id), '')::VARCHAR(5)         AS show_id,
    NULLIF(TRIM(type), '')::VARCHAR(10)           AS type,
    NULLIF(title, '')::VARCHAR(250)               AS title,
    NULLIF(director, '')::VARCHAR(550)            AS director,
    NULLIF(casts, '')::VARCHAR(1050)              AS casts,
    NULLIF(country, '')::VARCHAR(550)             AS country,
    NULLIF(date_added, '')::VARCHAR(55)           AS date_added,
    NULLIF(TRIM(release_year), '')::INT           AS release_year,
    NULLIF(TRIM(rating), '')::VARCHAR(15)         AS rating,
    NULLIF(TRIM(duration), '')::VARCHAR(15)       AS duration,
    NULLIF(listed_in, '')::VARCHAR(250)           AS listed_in,
    NULLIF(description, '')::VARCHAR(550)         AS description
FROM netflix_raw;


-- =====================================================================
-- SECTION 4 : LOADING THE CSV INTO netflix_raw
-- Supabase does not give superuser rights, so server-side COPY from a
-- file path is NOT available. Use one of:
--
--  Option A - Supabase dashboard
--    Table Editor -> netflix_raw -> Insert -> Import data from CSV.
--    Map the CSV column "cast" to the table column "casts".
--    (If mapping is not offered, open the CSV and rename the header
--     "cast" to "casts" first.)  Blank cells may arrive as NULL or ''
--    - the migration below handles both.
--
--  Option B - psql on your computer (ignores header names, maps by
--    column position, which already matches):
--      \copy netflix_raw FROM 'netflix_titles.csv' WITH (FORMAT csv, HEADER true)
--
--  Check:  SELECT COUNT(*) FROM netflix_raw;   -- expect 8807
-- =====================================================================


-- =====================================================================
-- SECTION 5 : MIGRATION  netflix_raw  ->  normalised tables
-- Re-runnable: every INSERT uses ON CONFLICT DO NOTHING.
-- Usage:  SELECT * FROM migrate_netflix_raw();
--
-- Cleaning rules applied (document these in the report, section 4.4):
--   * names are TRIMmed after splitting on commas (fixes the leading-
--     space bug that splits 'United States' into two countries);
--   * empty tokens from stray commas are dropped;
--   * 3 rows (s5542, s5795, s5814) have the duration shifted into the
--     rating column ('74 min'): it is moved to duration_minutes and
--     rating_code is set to NULL;
--   * 'xx min' -> duration_minutes (Movies), 'n Season(s)' -> seasons
--     (TV Shows); date_added text -> DATE (NULL kept as NULL).
-- Expected counts for the original CSV (de-duplicated):
--   shows 8807 | directors 4993 | cast_members 36439 | countries 122
--   genres 42  | show_directors 6977 | show_cast 64124
--   show_countries 10012 | show_genres 19323 | maturity_ratings 14
-- =====================================================================
CREATE OR REPLACE FUNCTION migrate_netflix_raw()
RETURNS TABLE (tbl TEXT, n_rows BIGINT)
LANGUAGE plpgsql
AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM netflix_raw) THEN
        RAISE EXCEPTION 'netflix_raw is empty - load netflix_titles.csv first (see SECTION 4).';
    END IF;

    -- 1. Rating lookup (14 codes found in the dataset).
    --    min_age values are a documented design choice, not Netflix data.
    INSERT INTO maturity_ratings (rating_code, min_age, description) VALUES
        ('TV-Y',    0,    'All children'),
        ('TV-G',    0,    'General audience'),
        ('G',       0,    'General audiences'),
        ('TV-Y7',   7,    'Directed to children age 7 and older'),
        ('TV-Y7-FV',7,    'Children 7+, fantasy violence'),
        ('PG',      10,   'Parental guidance suggested'),
        ('TV-PG',   10,   'Parental guidance suggested (TV)'),
        ('PG-13',   13,   'Parents strongly cautioned under 13'),
        ('TV-14',   14,   'Parents strongly cautioned under 14'),
        ('R',       17,   'Restricted, under 17 needs adult'),
        ('TV-MA',   17,   'Mature audiences only (TV)'),
        ('NC-17',   18,   'No one 17 and under admitted'),
        ('NR',      NULL, 'Not rated'),
        ('UR',      NULL, 'Unrated')
    ON CONFLICT (rating_code) DO NOTHING;

    -- 2. Shows
    INSERT INTO shows (show_id, type, title, release_year, date_added,
                       rating_code, duration_minutes, seasons, description)
    SELECT c.show_id,
           c.type,
           c.title,
           c.release_year,
           c.date_added,
           c.rating_code,
           CASE WHEN c.type = 'Movie'   THEN substring(c.dur FROM '^\d+')::SMALLINT END,
           CASE WHEN c.type = 'TV Show' THEN substring(c.dur FROM '^\d+')::SMALLINT END,
           c.description
    FROM (
        SELECT TRIM(r.show_id)                                   AS show_id,
               TRIM(r.type)                                      AS type,
               TRIM(r.title)                                     AS title,
               TRIM(r.release_year)::SMALLINT                    AS release_year,
               TO_DATE(NULLIF(TRIM(r.date_added), ''), 'FMMonth FMDD, YYYY') AS date_added,
               CASE WHEN r.rating ~ '^\s*\d+\s*min\s*$' THEN NULL
                    ELSE NULLIF(TRIM(r.rating), '') END          AS rating_code,
               COALESCE(NULLIF(TRIM(r.duration), ''),
                        CASE WHEN r.rating ~ '^\s*\d+\s*min\s*$' THEN TRIM(r.rating) END) AS dur,
               NULLIF(TRIM(r.description), '')                   AS description
        FROM netflix_raw r
    ) c
    ON CONFLICT (show_id) DO NOTHING;

    -- 3. Entity tables: split on comma, trim, drop empty tokens, de-duplicate
    INSERT INTO directors (director_name)
    SELECT nm FROM (
        SELECT DISTINCT TRIM(t.nm) AS nm
        FROM netflix_raw r, unnest(string_to_array(r.director, ',')) AS t(nm)
        WHERE TRIM(t.nm) <> ''
    ) x ORDER BY nm
    ON CONFLICT (director_name) DO NOTHING;

    INSERT INTO cast_members (cast_name)
    SELECT nm FROM (
        SELECT DISTINCT TRIM(t.nm) AS nm
        FROM netflix_raw r, unnest(string_to_array(r.casts, ',')) AS t(nm)
        WHERE TRIM(t.nm) <> ''
    ) x ORDER BY nm
    ON CONFLICT (cast_name) DO NOTHING;

    INSERT INTO countries (country_name)
    SELECT nm FROM (
        SELECT DISTINCT TRIM(t.nm) AS nm
        FROM netflix_raw r, unnest(string_to_array(r.country, ',')) AS t(nm)
        WHERE TRIM(t.nm) <> ''
    ) x ORDER BY nm
    ON CONFLICT (country_name) DO NOTHING;

    INSERT INTO genres (genre_name)
    SELECT nm FROM (
        SELECT DISTINCT TRIM(t.nm) AS nm
        FROM netflix_raw r, unnest(string_to_array(r.listed_in, ',')) AS t(nm)
        WHERE TRIM(t.nm) <> ''
    ) x ORDER BY nm
    ON CONFLICT (genre_name) DO NOTHING;

    -- 4. Junction tables
    INSERT INTO show_directors (show_id, director_id)
    SELECT DISTINCT TRIM(r.show_id), d.director_id
    FROM netflix_raw r
    CROSS JOIN LATERAL unnest(string_to_array(r.director, ',')) AS t(nm)
    JOIN directors d ON d.director_name = TRIM(t.nm)
    ON CONFLICT DO NOTHING;

    INSERT INTO show_cast (show_id, cast_id)
    SELECT DISTINCT TRIM(r.show_id), m.cast_id
    FROM netflix_raw r
    CROSS JOIN LATERAL unnest(string_to_array(r.casts, ',')) AS t(nm)
    JOIN cast_members m ON m.cast_name = TRIM(t.nm)
    ON CONFLICT DO NOTHING;

    INSERT INTO show_countries (show_id, country_id)
    SELECT DISTINCT TRIM(r.show_id), c.country_id
    FROM netflix_raw r
    CROSS JOIN LATERAL unnest(string_to_array(r.country, ',')) AS t(nm)
    JOIN countries c ON c.country_name = TRIM(t.nm)
    ON CONFLICT DO NOTHING;

    INSERT INTO show_genres (show_id, genre_id)
    SELECT DISTINCT TRIM(r.show_id), g.genre_id
    FROM netflix_raw r
    CROSS JOIN LATERAL unnest(string_to_array(r.listed_in, ',')) AS t(nm)
    JOIN genres g ON g.genre_name = TRIM(t.nm)
    ON CONFLICT DO NOTHING;

    -- 5. Verification report
    RETURN QUERY
              SELECT 'maturity_ratings'::TEXT, COUNT(*) FROM maturity_ratings
    UNION ALL SELECT 'shows',          COUNT(*) FROM shows
    UNION ALL SELECT 'directors',      COUNT(*) FROM directors
    UNION ALL SELECT 'cast_members',   COUNT(*) FROM cast_members
    UNION ALL SELECT 'countries',      COUNT(*) FROM countries
    UNION ALL SELECT 'genres',         COUNT(*) FROM genres
    UNION ALL SELECT 'show_directors', COUNT(*) FROM show_directors
    UNION ALL SELECT 'show_cast',      COUNT(*) FROM show_cast
    UNION ALL SELECT 'show_countries', COUNT(*) FROM show_countries
    UNION ALL SELECT 'show_genres',    COUNT(*) FROM show_genres;
END;
$$;


-- =====================================================================
-- SECTION 6 : OPTIONAL RESET (destructive - leave commented out)
-- Uncomment and run only if you want to wipe everything and start over.
-- =====================================================================
-- DROP VIEW  IF EXISTS netflix;
-- DROP FUNCTION IF EXISTS migrate_netflix_raw();
-- DROP TABLE IF EXISTS audit_log, user_recommendations, user_ratings, users,
--     show_countries, show_genres, show_cast, show_directors,
--     countries, genres, cast_members, directors, shows,
--     maturity_ratings, netflix_raw CASCADE;

-- ================================ END ================================
