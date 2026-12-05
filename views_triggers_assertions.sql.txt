-- ============================================================================
-- File 3 of 4: views_triggers_assertions.sql
-- Project: Netflix Content & Recommendation DBMS Mini Project (VTU 3rd Sem CSE)
-- Target:  Supabase (PostgreSQL 15+, non-superuser execution)
--
-- Prerequisites:
--   1. schema.sql executed (14 normalized tables + netflix_raw + netflix view)
--   2. seed_synthetic_data.sql executed (200 users, 5,062 ratings)
--
-- Contents:
--   SECTION 1 : Views (Standard, Updatable w/ CHECK OPTION, Read-Only, Materialized)
--   SECTION 2 : Triggers (Audit Logging, updated_at Maintenance, MV Refresh)
--   SECTION 3 : Assertions (Commented SQL-92 CREATE ASSERTION + Trigger Equivalents)
--   SECTION 4 : Recommendation Engine (refresh_user_recommendations())
--   SECTION 5 : Execution & Verification Queries (+ Commented Negative Tests)
-- ============================================================================


-- ============================================================================
-- SECTION 1: VIEWS
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1A. Materialized View: mv_show_rating_summary
--     Created first so analytical views can reference it if desired.
--     Includes a UNIQUE INDEX on show_id to support REFRESH MATERIALIZED VIEW
--     CONCURRENTLY outside of trigger/transaction blocks.
-- ----------------------------------------------------------------------------
DROP MATERIALIZED VIEW IF EXISTS mv_show_rating_summary CASCADE;

CREATE MATERIALIZED VIEW mv_show_rating_summary AS
SELECT
    s.show_id,
    s.title,
    s.type,
    s.release_year,
    s.rating_code,
    mr.min_age,
    COUNT(ur.user_id)::INT                                      AS total_ratings,
    ROUND(AVG(ur.rating)::NUMERIC, 2)                           AS avg_rating,
    MIN(ur.rating)                                              AS min_rating,
    MAX(ur.rating)                                              AS max_rating,
    MAX(ur.rated_at)                                            AS last_rated_at
FROM shows s
LEFT JOIN maturity_ratings mr
    ON mr.rating_code = s.rating_code
LEFT JOIN user_ratings ur
    ON ur.show_id = s.show_id
GROUP BY
    s.show_id,
    s.title,
    s.type,
    s.release_year,
    s.rating_code,
    mr.min_age
WITH DATA;

-- Required unique index for REFRESH MATERIALIZED VIEW CONCURRENTLY
CREATE UNIQUE INDEX idx_mv_show_rating_summary_show_id
    ON mv_show_rating_summary (show_id);

-- Supporting indexes for leaderboard & type-filtered queries
CREATE INDEX idx_mv_show_rating_summary_top
    ON mv_show_rating_summary (avg_rating DESC NULLS LAST, total_ratings DESC);

CREATE INDEX idx_mv_show_rating_summary_type
    ON mv_show_rating_summary (type, avg_rating DESC NULLS LAST);


-- ----------------------------------------------------------------------------
-- 1B. Standard View: v_show_catalog (Normalized Content Summary)
--     Aggregates each show's genres, countries, and directors cleanly without
--     Cartesian row multiplication by pre-aggregating each junction table.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_show_catalog AS
WITH genre_agg AS (
    SELECT
        sg.show_id,
        STRING_AGG(g.genre_name, ', ' ORDER BY g.genre_name) AS genres
    FROM show_genres sg
    JOIN genres g ON g.genre_id = sg.genre_id
    GROUP BY sg.show_id
),
country_agg AS (
    SELECT
        sc.show_id,
        STRING_AGG(c.country_name, ', ' ORDER BY c.country_name) AS countries
    FROM show_countries sc
    JOIN countries c ON c.country_id = sc.country_id
    GROUP BY sc.show_id
),
director_agg AS (
    SELECT
        sd.show_id,
        STRING_AGG(d.director_name, ', ' ORDER BY d.director_name) AS directors
    FROM show_directors sd
    JOIN directors d ON d.director_id = sd.director_id
    GROUP BY sd.show_id
)
SELECT
    s.show_id,
    s.type,
    s.title,
    s.release_year,
    s.date_added,
    s.rating_code,
    mr.min_age,
    mr.description                  AS maturity_description,
    s.duration_minutes,
    s.seasons,
    COALESCE(ga.genres, 'Uncategorized')    AS genres,
    COALESCE(ca.countries, 'Unspecified')   AS countries,
    COALESCE(da.directors, 'Unknown')       AS directors,
    COALESCE(mrs.total_ratings, 0)          AS total_ratings,
    mrs.avg_rating,
    s.description,
    s.created_at,
    s.updated_at
FROM shows s
LEFT JOIN maturity_ratings mr        ON mr.rating_code = s.rating_code
LEFT JOIN genre_agg ga               ON ga.show_id = s.show_id
LEFT JOIN country_agg ca             ON ca.show_id = s.show_id
LEFT JOIN director_agg da            ON da.show_id = s.show_id
LEFT JOIN mv_show_rating_summary mrs ON mrs.show_id = s.show_id;


-- ----------------------------------------------------------------------------
-- 1C. Standard View: v_top_rated_shows (Top-Rated Movies & TV Shows)
--     Ranks rated shows overall and within their content type (Movie / TV Show).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_top_rated_shows AS
SELECT
    mrs.show_id,
    mrs.title,
    mrs.type,
    mrs.release_year,
    mrs.rating_code,
    mrs.min_age,
    mrs.total_ratings,
    mrs.avg_rating,
    mrs.min_rating,
    mrs.max_rating,
    DENSE_RANK() OVER (
        PARTITION BY mrs.type
        ORDER BY mrs.avg_rating DESC, mrs.total_ratings DESC, mrs.title
    ) AS rank_within_type,
    DENSE_RANK() OVER (
        ORDER BY mrs.avg_rating DESC, mrs.total_ratings DESC, mrs.title
    ) AS overall_rank
FROM mv_show_rating_summary mrs
WHERE mrs.total_ratings >= 1
  AND mrs.avg_rating IS NOT NULL;


-- ----------------------------------------------------------------------------
-- 1D. Standard View: v_genre_recommendations (Genre-Wise Recommendations)
--     Exposes personalized recommendations enriched with user, genre, and
--     maturity metadata, plus a per-user per-genre rank.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_genre_recommendations AS
SELECT
    urc.user_id,
    u.username,
    EXTRACT(YEAR FROM age(CURRENT_DATE, u.date_of_birth))::INT AS user_age,
    g.genre_id,
    g.genre_name,
    s.show_id,
    s.title,
    s.type,
    s.release_year,
    s.rating_code,
    mr.min_age,
    urc.score,
    urc.reason,
    urc.generated_at,
    ROW_NUMBER() OVER (
        PARTITION BY urc.user_id, g.genre_id
        ORDER BY urc.score DESC, s.release_year DESC, s.title
    ) AS genre_rec_rank
FROM user_recommendations urc
JOIN users u              ON u.user_id = urc.user_id
JOIN shows s              ON s.show_id = urc.show_id
LEFT JOIN maturity_ratings mr ON mr.rating_code = s.rating_code
JOIN show_genres sg       ON sg.show_id = s.show_id
JOIN genres g             ON g.genre_id = sg.genre_id;


-- ----------------------------------------------------------------------------
-- 1E. Updatable View (WITH CHECK OPTION): v_modern_movies_updatable
--     Automatically updatable in PostgreSQL (single base table, no aggregates,
--     no GROUP BY/DISTINCT/joins). WITH CHECK OPTION prevents INSERT/UPDATE
--     through this view that violates type = 'Movie', release_year >= 2000,
--     or non-null seasons on a movie.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_modern_movies_updatable AS
SELECT
    show_id,
    type,
    title,
    release_year,
    date_added,
    rating_code,
    duration_minutes,
    seasons,
    description
FROM shows
WHERE type = 'Movie'
  AND release_year >= 2000
  AND seasons IS NULL
WITH LOCAL CHECK OPTION;


-- ----------------------------------------------------------------------------
-- 1F. Read-Only Analytical View: v_content_genre_analytics
--     Read-only by SQL/PostgreSQL rules because it uses multi-table JOINs,
--     GROUP BY, and aggregate/window functions.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_content_genre_analytics AS
SELECT
    g.genre_id,
    g.genre_name,
    COUNT(DISTINCT s.show_id)::INT                                      AS total_titles,
    COUNT(DISTINCT s.show_id) FILTER (WHERE s.type = 'Movie')::INT      AS movie_count,
    COUNT(DISTINCT s.show_id) FILTER (WHERE s.type = 'TV Show')::INT    AS tv_show_count,
    ROUND(AVG(s.release_year)::NUMERIC, 1)                              AS avg_release_year,
    ROUND(AVG(s.duration_minutes) FILTER (WHERE s.type = 'Movie')::NUMERIC, 1)
                                                                        AS avg_movie_duration_mins,
    COALESCE(SUM(mrs.total_ratings), 0)::INT                            AS total_user_ratings,
    ROUND(AVG(mrs.avg_rating)::NUMERIC, 2)                              AS avg_user_rating,
    ROUND(
        100.0 * COUNT(DISTINCT s.show_id)
        / NULLIF((SELECT COUNT(*) FROM shows), 0),
        2
    )                                                                   AS catalog_coverage_pct
FROM genres g
JOIN show_genres sg              ON sg.genre_id = g.genre_id
JOIN shows s                     ON s.show_id = sg.show_id
LEFT JOIN mv_show_rating_summary mrs ON mrs.show_id = s.show_id
GROUP BY g.genre_id, g.genre_name;


-- ============================================================================
-- SECTION 2: TRIGGERS
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 2A. Audit Trigger Function for `shows` and `user_ratings`
--     Writes INSERT, UPDATE, and DELETE snapshots (JSONB old_data / new_data)
--     into `audit_log`. Reads optional `app.current_user` session setting
--     (useful from the Flask app) and falls back to PostgreSQL `current_user`.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_log_table_audit()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_row_key    TEXT;
    v_old_data   JSONB;
    v_new_data   JSONB;
    v_changed_by TEXT;
BEGIN
    v_changed_by := COALESCE(
        NULLIF(current_setting('app.current_user', true), ''),
        current_user
    );

    IF TG_TABLE_NAME = 'shows' THEN
        v_row_key := COALESCE(NEW.show_id, OLD.show_id)::TEXT;
    ELSIF TG_TABLE_NAME = 'user_ratings' THEN
        v_row_key := COALESCE(NEW.user_id, OLD.user_id)::TEXT
                     || ':' ||
                     COALESCE(NEW.show_id, OLD.show_id)::TEXT;
    ELSE
        v_row_key := 'unknown';
    END IF;

    IF TG_OP = 'INSERT' THEN
        v_old_data := NULL;
        v_new_data := to_jsonb(NEW);
    ELSIF TG_OP = 'UPDATE' THEN
        v_old_data := to_jsonb(OLD);
        v_new_data := to_jsonb(NEW);
    ELSIF TG_OP = 'DELETE' THEN
        v_old_data := to_jsonb(OLD);
        v_new_data := NULL;
    END IF;

    INSERT INTO audit_log (
        table_name,
        operation,
        row_key,
        old_data,
        new_data,
        changed_by,
        changed_at
    )
    VALUES (
        TG_TABLE_NAME,
        TG_OP,
        v_row_key,
        v_old_data,
        v_new_data,
        v_changed_by,
        NOW()
    );

    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_03_shows_audit ON shows;
CREATE TRIGGER trg_03_shows_audit
    AFTER INSERT OR UPDATE OR DELETE ON shows
    FOR EACH ROW
    EXECUTE FUNCTION fn_log_table_audit();

DROP TRIGGER IF EXISTS trg_03_user_ratings_audit ON user_ratings;
CREATE TRIGGER trg_03_user_ratings_audit
    AFTER INSERT OR UPDATE OR DELETE ON user_ratings
    FOR EACH ROW
    EXECUTE FUNCTION fn_log_table_audit();


-- ----------------------------------------------------------------------------
-- 2B. BEFORE UPDATE Trigger on `shows` to maintain `updated_at = NOW()`
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_shows_set_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at := NOW();
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_02_shows_set_updated_at ON shows;
CREATE TRIGGER trg_02_shows_set_updated_at
    BEFORE UPDATE ON shows
    FOR EACH ROW
    EXECUTE FUNCTION fn_shows_set_updated_at();


-- ----------------------------------------------------------------------------
-- 2C. Rating Summary Refresh Trigger on `user_ratings`
--     PostgreSQL Note (important for viva):
--       1. REFRESH MATERIALIZED VIEW CONCURRENTLY cannot execute inside a
--          function or transaction block (including triggers).
--       2. Therefore, this trigger runs a standard REFRESH MATERIALIZED VIEW
--          using FOR EACH STATEMENT (once per DML statement, not per row) so
--          even bulk inserts refresh the summary only once.
--       3. Outside triggers (e.g., cron or admin endpoint), callers can use:
--          REFRESH MATERIALIZED VIEW CONCURRENTLY mv_show_rating_summary;
--          thanks to `idx_mv_show_rating_summary_show_id`.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_refresh_show_rating_summary()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    REFRESH MATERIALIZED VIEW mv_show_rating_summary;
    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_04_user_ratings_refresh_summary ON user_ratings;
CREATE TRIGGER trg_04_user_ratings_refresh_summary
    AFTER INSERT OR UPDATE OR DELETE ON user_ratings
    FOR EACH STATEMENT
    EXECUTE FUNCTION fn_refresh_show_rating_summary();


-- ============================================================================
-- SECTION 3: ASSERTIONS (SQL-92 REPORT BLOCK + POSTGRESQL TRIGGER EQUIVALENTS)
-- ============================================================================
-- Why triggers are required in PostgreSQL 15:
--   * Table-level CHECK constraints cannot contain subqueries across tables
--     (e.g., joining `users`, `shows`, and `maturity_ratings`) and cannot
--     depend on non-IMMUTABLE functions such as `CURRENT_DATE`.
--   * Standard SQL-92 `CREATE ASSERTION` handles database-wide invariants,
--     but PostgreSQL does not implement `CREATE ASSERTION`.
--   * Below are the formal SQL-92 `CREATE ASSERTION` statements for the
--     project report/viva, followed by working PostgreSQL triggers.

/*
-- [Report / Viva Reference Only - Standard SQL-92 Syntax]

-- Assertion 1: Age-restriction rule on user_ratings
-- A user whose age is strictly below the show's maturity minimum age
-- cannot rate that show (ratings with min_age IS NULL such as NR/UR are exempt).
CREATE ASSERTION chk_user_rating_age_restriction
CHECK (
    NOT EXISTS (
        SELECT 1
        FROM user_ratings ur
        JOIN users u             ON u.user_id = ur.user_id
        JOIN shows s             ON s.show_id = ur.show_id
        JOIN maturity_ratings mr ON mr.rating_code = s.rating_code
        WHERE mr.min_age IS NOT NULL
          AND EXTRACT(YEAR FROM age(CURRENT_DATE, u.date_of_birth)) < mr.min_age
    )
);

-- Assertion 2: Upper-bound release year rule on shows
-- A show's release_year cannot exceed next calendar year (current year + 1).
CREATE ASSERTION chk_show_release_year_upper_bound
CHECK (
    NOT EXISTS (
        SELECT 1
        FROM shows s
        WHERE s.release_year > EXTRACT(YEAR FROM CURRENT_DATE) + 1
    )
);
*/


-- ----------------------------------------------------------------------------
-- 3A. Working Trigger Equivalent 1: Age-Restriction Check on `user_ratings`
--     Fires BEFORE INSERT OR UPDATE FOR EACH ROW on `user_ratings`.
--     Raises SQLSTATE 23514 (check_violation) if user's age < min_age.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_enforce_rating_age_restriction()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_username     TEXT;
    v_dob          DATE;
    v_user_age     INT;
    v_show_title   TEXT;
    v_rating_code  TEXT;
    v_min_age      INT;
BEGIN
    SELECT u.username, u.date_of_birth
      INTO v_username, v_dob
      FROM users u
     WHERE u.user_id = NEW.user_id;

    -- Let PostgreSQL's native FK constraint handle nonexistent user_id
    IF NOT FOUND THEN
        RETURN NEW;
    END IF;

    SELECT s.title, s.rating_code, mr.min_age
      INTO v_show_title, v_rating_code, v_min_age
      FROM shows s
      LEFT JOIN maturity_ratings mr
        ON mr.rating_code = s.rating_code
     WHERE s.show_id = NEW.show_id;

    -- Let PostgreSQL's native FK constraint handle nonexistent show_id
    IF NOT FOUND THEN
        RETURN NEW;
    END IF;

    -- Ignore rule when min_age IS NULL (e.g., NR / UR / unrated)
    IF v_min_age IS NULL THEN
        RETURN NEW;
    END IF;

    IF v_dob IS NULL THEN
        RAISE EXCEPTION
            'Age verification failed: user "%" (id=%) has no date_of_birth on file to rate "%" (rating %, min age %).',
            v_username, NEW.user_id, v_show_title, v_rating_code, v_min_age
            USING ERRCODE = 'check_violation',
                  HINT = 'Set date_of_birth for the user before rating age-restricted titles.';
    END IF;

    v_user_age := EXTRACT(YEAR FROM age(CURRENT_DATE, v_dob))::INT;

    IF v_user_age < v_min_age THEN
        RAISE EXCEPTION
            'Age restriction violation: user "%" (age %) cannot rate "%" (rated %, minimum age %).',
            v_username, v_user_age, v_show_title, v_rating_code, v_min_age
            USING ERRCODE = 'check_violation',
                  DETAIL = format(
                      'user_id=%s, show_id=%s, user_age=%s, required_min_age=%s',
                      NEW.user_id, NEW.show_id, v_user_age, v_min_age
                  ),
                  HINT = 'Choose a title whose maturity rating min_age is <= user age (or NULL).';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_01_user_ratings_age_restriction ON user_ratings;
CREATE TRIGGER trg_01_user_ratings_age_restriction
    BEFORE INSERT OR UPDATE ON user_ratings
    FOR EACH ROW
    EXECUTE FUNCTION fn_enforce_rating_age_restriction();


-- ----------------------------------------------------------------------------
-- 3B. Working Trigger Equivalent 2: Upper-Bound Release Year Check on `shows`
--     Fires BEFORE INSERT OR UPDATE FOR EACH ROW on `shows`.
--     Enforces: shows.release_year <= EXTRACT(YEAR FROM CURRENT_DATE) + 1
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_enforce_show_release_year()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_max_allowed_year INT;
BEGIN
    v_max_allowed_year := EXTRACT(YEAR FROM CURRENT_DATE)::INT + 1;

    IF NEW.release_year IS NOT NULL AND NEW.release_year > v_max_allowed_year THEN
        RAISE EXCEPTION
            'Invalid release_year % for show "%": cannot exceed % (current year + 1).',
            NEW.release_year, COALESCE(NEW.title, NEW.show_id), v_max_allowed_year
            USING ERRCODE = 'check_violation',
                  DETAIL = format(
                      'show_id=%s, release_year=%s, max_allowed_year=%s',
                      NEW.show_id, NEW.release_year, v_max_allowed_year
                  ),
                  HINT = format('Use a release_year <= %s.', v_max_allowed_year);
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_01_shows_validate_release_year ON shows;
CREATE TRIGGER trg_01_shows_validate_release_year
    BEFORE INSERT OR UPDATE ON shows
    FOR EACH ROW
    EXECUTE FUNCTION fn_enforce_show_release_year();


-- ============================================================================
-- SECTION 4: RECOMMENDATION FUNCTION (refresh_user_recommendations)
-- ============================================================================
-- Infers each user's top genres from their high ratings (rating >= 4), then
-- recommends unseen, well-rated (avg_rating >= 3.0), age-appropriate shows
-- using multi-table joins, aggregates, and window functions.
--
-- Parameters:
--   p_user_id        : Optional user_id to refresh a single user (NULL = all users)
--   p_limit_per_user : Max recommendations stored per user (default 10)
--
-- Returns:
--   Total number of recommendation rows inserted into `user_recommendations`.
-- ============================================================================
CREATE OR REPLACE FUNCTION refresh_user_recommendations(
    p_user_id        BIGINT DEFAULT NULL,
    p_limit_per_user INT    DEFAULT 10
)
RETURNS INT
LANGUAGE plpgsql
AS $$
DECLARE
    v_inserted_count INT := 0;
BEGIN
    IF p_limit_per_user IS NULL OR p_limit_per_user < 1 THEN
        RAISE EXCEPTION 'p_limit_per_user must be >= 1 (got %)', p_limit_per_user;
    END IF;

    -- Clear stale recommendations for target scope
    IF p_user_id IS NULL THEN
        DELETE FROM user_recommendations;
    ELSE
        DELETE FROM user_recommendations
         WHERE user_id = p_user_id;
    END IF;

    WITH target_users AS (
        SELECT
            u.user_id,
            CASE
                WHEN u.date_of_birth IS NOT NULL
                THEN EXTRACT(YEAR FROM age(CURRENT_DATE, u.date_of_birth))::INT
                ELSE NULL
            END AS age_years
        FROM users u
        WHERE p_user_id IS NULL
           OR u.user_id = p_user_id
    ),
    -- 1. Infer genre affinity per user from high ratings (>= 4)
    user_genre_stats AS (
        SELECT
            ur.user_id,
            g.genre_id,
            g.genre_name,
            COUNT(*)::INT                      AS high_rating_count,
            ROUND(AVG(ur.rating)::NUMERIC, 2)  AS avg_user_genre_rating,
            DENSE_RANK() OVER (
                PARTITION BY ur.user_id
                ORDER BY COUNT(*) DESC, AVG(ur.rating) DESC, g.genre_name
            ) AS genre_rank
        FROM user_ratings ur
        JOIN target_users tu ON tu.user_id = ur.user_id
        JOIN show_genres sg  ON sg.show_id = ur.show_id
        JOIN genres g        ON g.genre_id = sg.genre_id
        WHERE ur.rating >= 4
        GROUP BY ur.user_id, g.genre_id, g.genre_name
    ),
    top_user_genres AS (
        SELECT
            user_id,
            genre_id,
            genre_name,
            high_rating_count,
            avg_user_genre_rating
        FROM user_genre_stats
        WHERE genre_rank <= 3
    ),
    -- 2. Compute community quality metrics per show
    show_quality AS (
        SELECT
            ur.show_id,
            COUNT(*)::INT                      AS rating_count,
            ROUND(AVG(ur.rating)::NUMERIC, 2)  AS avg_rating
        FROM user_ratings ur
        GROUP BY ur.show_id
        HAVING AVG(ur.rating) >= 3.0
    ),
    -- 3. Genre-affinity candidate shows (unseen, well-rated, age-appropriate)
    affinity_candidates AS (
        SELECT
            tu.user_id,
            s.show_id,
            1 AS match_tier,
            sq.avg_rating,
            sq.rating_count,
            ROUND(
                (
                    5.0 * (
                        0.55 * LEAST(sq.avg_rating / 5.0, 1.0)
                        + 0.30 * LEAST(COUNT(DISTINCT tug.genre_id)::NUMERIC / 3.0, 1.0)
                        + 0.15 * LEAST(LN(sq.rating_count + 1) / LN(20.0), 1.0)
                    )
                )::NUMERIC,
                2
            ) AS score,
            format(
                'Top genre match (%s) | Avg %s/5 from %s ratings',
                STRING_AGG(DISTINCT tug.genre_name, ', ' ORDER BY tug.genre_name),
                sq.avg_rating,
                sq.rating_count
            ) AS reason
        FROM target_users tu
        JOIN top_user_genres tug      ON tug.user_id = tu.user_id
        JOIN show_genres sg           ON sg.genre_id = tug.genre_id
        JOIN shows s                  ON s.show_id = sg.show_id
        JOIN show_quality sq          ON sq.show_id = s.show_id
        LEFT JOIN maturity_ratings mr ON mr.rating_code = s.rating_code
        WHERE (
                mr.min_age IS NULL
                OR (tu.age_years IS NOT NULL AND tu.age_years >= mr.min_age)
              )
          AND NOT EXISTS (
                SELECT 1
                FROM user_ratings ur_seen
                WHERE ur_seen.user_id = tu.user_id
                  AND ur_seen.show_id = s.show_id
              )
        GROUP BY
            tu.user_id,
            s.show_id,
            sq.avg_rating,
            sq.rating_count
    ),
    -- 4. Bounded popular picks per maturity tier (fast cold-start / sparse-catalog fallback)
    top_popular_by_age AS (
        SELECT
            ranked_pop.show_id,
            ranked_pop.min_age,
            ranked_pop.avg_rating,
            ranked_pop.rating_count
        FROM (
            SELECT
                s2.show_id,
                mr2.min_age,
                sq2.avg_rating,
                sq2.rating_count,
                ROW_NUMBER() OVER (
                    PARTITION BY COALESCE(mr2.min_age, -1)
                    ORDER BY sq2.avg_rating DESC, sq2.rating_count DESC, s2.show_id
                ) AS tier_rank
            FROM show_quality sq2
            JOIN shows s2                  ON s2.show_id = sq2.show_id
            LEFT JOIN maturity_ratings mr2 ON mr2.rating_code = s2.rating_code
        ) ranked_pop
        WHERE ranked_pop.tier_rank <= (p_limit_per_user + 15)
    ),
    fallback_candidates AS (
        SELECT
            tu.user_id,
            tp.show_id,
            2 AS match_tier,
            tp.avg_rating,
            tp.rating_count,
            ROUND(
                (
                    5.0 * (
                        0.75 * LEAST(tp.avg_rating / 5.0, 1.0)
                        + 0.25 * LEAST(LN(tp.rating_count + 1) / LN(20.0), 1.0)
                    )
                )::NUMERIC,
                2
            ) AS score,
            format(
                'Popular age-appropriate pick | Avg %s/5 from %s ratings',
                tp.avg_rating,
                tp.rating_count
            ) AS reason
        FROM target_users tu
        JOIN top_popular_by_age tp
          ON (
                tp.min_age IS NULL
                OR (tu.age_years IS NOT NULL AND tu.age_years >= tp.min_age)
             )
        WHERE NOT EXISTS (
                SELECT 1
                FROM user_ratings ur_seen
                WHERE ur_seen.user_id = tu.user_id
                  AND ur_seen.show_id = tp.show_id
              )
          AND NOT EXISTS (
                SELECT 1
                FROM affinity_candidates ac
                WHERE ac.user_id = tu.user_id
                  AND ac.show_id = tp.show_id
              )
    ),
    combined_candidates AS (
        SELECT * FROM affinity_candidates
        UNION ALL
        SELECT * FROM fallback_candidates
    ),
    ranked_recommendations AS (
        SELECT
            cc.user_id,
            cc.show_id,
            cc.score,
            cc.reason,
            ROW_NUMBER() OVER (
                PARTITION BY cc.user_id
                ORDER BY cc.match_tier ASC, cc.score DESC, cc.avg_rating DESC, cc.rating_count DESC, cc.show_id
            ) AS rec_rank
        FROM combined_candidates cc
    )
    INSERT INTO user_recommendations (user_id, show_id, score, reason, generated_at)
    SELECT
        rr.user_id,
        rr.show_id,
        rr.score,
        rr.reason,
        NOW()
    FROM ranked_recommendations rr
    WHERE rr.rec_rank <= p_limit_per_user;

    GET DIAGNOSTICS v_inserted_count = ROW_COUNT;
    RETURN v_inserted_count;
END;
$$;


-- ============================================================================
-- SECTION 5: POPULATE RECOMMENDATIONS & VERIFY
-- ============================================================================

-- Populate recommendations for all 200 seeded users
SELECT refresh_user_recommendations() AS recommendations_generated;

-- Quick summary check (safe read-only verification)
SELECT
    (SELECT COUNT(*) FROM mv_show_rating_summary)              AS mv_total_shows,
    (SELECT COUNT(*) FROM v_top_rated_shows)                   AS rated_shows_in_view,
    (SELECT COUNT(*) FROM v_content_genre_analytics)           AS genres_analyzed,
    (SELECT COUNT(*) FROM user_recommendations)                AS total_recommendations,
    (SELECT COUNT(DISTINCT user_id) FROM user_recommendations) AS users_with_recommendations;


-- ============================================================================
-- OPTIONAL NEGATIVE TESTS (Run individually in SQL Editor to verify guards)
-- ============================================================================
/*
-- Test 1: Age-restriction trigger (kid_demo is aged 10; should FAIL on an R / TV-MA show)
INSERT INTO user_ratings (user_id, show_id, rating, review)
SELECT u.user_id, s.show_id, 5, 'Should fail age check'
FROM users u
JOIN shows s ON s.rating_code IN ('R', 'TV-MA')
WHERE u.username = 'kid_demo'
LIMIT 1;

-- Test 2: Upper-bound release_year trigger (should FAIL for year = current year + 5)
INSERT INTO shows (show_id, type, title, release_year, rating_code, duration_minutes)
VALUES ('s_test_future', 'Movie', 'Future Sci-Fi Test', EXTRACT(YEAR FROM CURRENT_DATE)::INT + 5, 'PG-13', 110);

-- Test 3: Updatable view WITH CHECK OPTION (should FAIL when inserting pre-2000 movie)
INSERT INTO v_modern_movies_updatable (show_id, type, title, release_year, rating_code, duration_minutes)
VALUES ('s_test_old', 'Movie', 'Classic 1990 Film', 1990, 'PG', 95);

-- Test 4: Read-only analytical view (should FAIL with "cannot insert into view")
DELETE FROM v_content_genre_analytics WHERE genre_name = 'Dramas';

-- Test 5: Audit log verification after a benign update & rollback or cleanup
UPDATE shows SET title = title WHERE show_id = 's1';
SELECT audit_id, table_name, operation, row_key, changed_by, changed_at
FROM audit_log
ORDER BY audit_id DESC
LIMIT 5;
*/
