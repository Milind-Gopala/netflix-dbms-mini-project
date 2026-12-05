-- ============================================================================
-- File 4 of 4: queries.sql
-- Project: Netflix Content & Recommendation DBMS Mini Project (VTU 3rd Sem CSE)
-- Target:  Supabase (PostgreSQL 15+, non-superuser execution)
--
-- Prerequisites:
--   1. schema.sql executed
--   2. seed_synthetic_data.sql executed
--   3. views_triggers_assertions.sql executed
--
-- Contents:
--   PART 1 : 15 Original Business Problems Ported to Normalized Schema
--   PART 2 : Legacy Compatibility View (`netflix`) vs. Normalized Schema Fixes
--   PART 3 : VTU DBMS Syllabus Queries
--            - 3A. Multi-Table Joins (4+ tables)
--            - 3B. Correlated Subqueries
--            - 3C. EXISTS / NOT EXISTS & Relational Division
--            - 3D. Set Operations (UNION / INTERSECT / EXCEPT)
--            - 3E. Window Functions (RANK / DENSE_RANK / Running Totals)
--            - 3F. Stored Procedure & Explicit PL/pgSQL Cursor Demo
--            - 3G. Transaction (BEGIN / SAVEPOINT / ROLLBACK / COMMIT)
--                  & Concurrency (SELECT ... FOR UPDATE) Demo
-- ============================================================================


-- ============================================================================
-- PART 1: 15 BUSINESS PROBLEMS PORTED TO THE NORMALIZED SCHEMA
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Q1. Count the number of Movies vs TV Shows
-- ----------------------------------------------------------------------------
SELECT
    type,
    COUNT(*) AS total_content
FROM shows
GROUP BY type
ORDER BY total_content DESC;


-- ----------------------------------------------------------------------------
-- Q2. Find the most common rating for Movies and TV Shows
-- ----------------------------------------------------------------------------
WITH rating_counts AS (
    SELECT
        type,
        COALESCE(rating_code, 'Unrated') AS rating_code,
        COUNT(*)                         AS rating_count
    FROM shows
    GROUP BY type, COALESCE(rating_code, 'Unrated')
),
ranked_ratings AS (
    SELECT
        type,
        rating_code,
        rating_count,
        RANK() OVER (
            PARTITION BY type
            ORDER BY rating_count DESC
        ) AS rnk
    FROM rating_counts
)
SELECT
    type,
    rating_code AS most_frequent_rating,
    rating_count
FROM ranked_ratings
WHERE rnk = 1
ORDER BY type;


-- ----------------------------------------------------------------------------
-- Q3. List all Movies released in a specific year (e.g., 2020)
--     (Fixes original query which forgot `type = 'Movie'`)
-- ----------------------------------------------------------------------------
SELECT
    show_id,
    title,
    release_year,
    rating_code,
    duration_minutes
FROM shows
WHERE type = 'Movie'
  AND release_year = 2020
ORDER BY title;


-- ----------------------------------------------------------------------------
-- Q4. Find the top 5 countries with the most content on Netflix
-- ----------------------------------------------------------------------------
SELECT
    c.country_name,
    COUNT(sc.show_id) AS total_content
FROM countries c
JOIN show_countries sc ON sc.country_id = c.country_id
GROUP BY c.country_id, c.country_name
ORDER BY total_content DESC, c.country_name
LIMIT 5;


-- ----------------------------------------------------------------------------
-- Q5. Identify the longest movie
--     (Fixes original NULLS FIRST bug in DESC ordering)
-- ----------------------------------------------------------------------------
SELECT
    show_id,
    title,
    release_year,
    rating_code,
    duration_minutes
FROM shows
WHERE type = 'Movie'
  AND duration_minutes = (
      SELECT MAX(duration_minutes)
      FROM shows
      WHERE type = 'Movie'
  );


-- ----------------------------------------------------------------------------
-- Q6. Find content added in the last 5 years
--     (Anchored to MAX(date_added) instead of CURRENT_DATE so 2021 dataset
--      returns accurate results regardless of execution year)
-- ----------------------------------------------------------------------------
WITH max_dt AS (
    SELECT MAX(date_added) AS latest_date_added
    FROM shows
)
SELECT
    s.show_id,
    s.type,
    s.title,
    s.date_added,
    s.release_year,
    s.rating_code
FROM shows s
CROSS JOIN max_dt m
WHERE s.date_added >= (m.latest_date_added - INTERVAL '5 years')::DATE
ORDER BY s.date_added DESC, s.title;


-- ----------------------------------------------------------------------------
-- Q7. Find all the Movies / TV Shows by director 'Rajiv Chilaka'
-- ----------------------------------------------------------------------------
SELECT
    s.show_id,
    s.type,
    s.title,
    s.release_year,
    s.rating_code,
    d.director_name
FROM shows s
JOIN show_directors sd ON sd.show_id = s.show_id
JOIN directors d       ON d.director_id = sd.director_id
WHERE d.director_name = 'Rajiv Chilaka'
ORDER BY s.release_year DESC, s.title;


-- ----------------------------------------------------------------------------
-- Q8. List all TV Shows with more than 5 seasons
-- ----------------------------------------------------------------------------
SELECT
    show_id,
    title,
    release_year,
    rating_code,
    seasons
FROM shows
WHERE type = 'TV Show'
  AND seasons > 5
ORDER BY seasons DESC, title;


-- ----------------------------------------------------------------------------
-- Q9. Count the number of content items in each genre
-- ----------------------------------------------------------------------------
SELECT
    g.genre_name,
    COUNT(sg.show_id) AS total_content
FROM genres g
JOIN show_genres sg ON sg.genre_id = g.genre_id
GROUP BY g.genre_id, g.genre_name
ORDER BY total_content DESC, g.genre_name;


-- ----------------------------------------------------------------------------
-- Q10. Find each year and the percentage share of India content releases;
--      return the top 5 years with the highest share
--      (Includes co-productions via normalized show_countries)
-- ----------------------------------------------------------------------------
WITH india_shows AS (
    SELECT
        s.show_id,
        s.release_year
    FROM shows s
    JOIN show_countries sc ON sc.show_id = s.show_id
    JOIN countries c       ON c.country_id = sc.country_id
    WHERE c.country_name = 'India'
),
india_total AS (
    SELECT COUNT(*)::NUMERIC AS total_india_titles
    FROM india_shows
)
SELECT
    'India'::TEXT AS country,
    i.release_year,
    COUNT(i.show_id) AS total_release,
    ROUND((COUNT(i.show_id)::NUMERIC / NULLIF(t.total_india_titles, 0)) * 100, 2) AS avg_release_pct
FROM india_shows i
CROSS JOIN india_total t
GROUP BY i.release_year, t.total_india_titles
ORDER BY avg_release_pct DESC, total_release DESC
LIMIT 5;


-- ----------------------------------------------------------------------------
-- Q11. List all Movies that are Documentaries
--      (Fixes original LIKE '%Documentaries' missing multi-genre movies and TV filter)
-- ----------------------------------------------------------------------------
SELECT
    s.show_id,
    s.title,
    s.release_year,
    s.rating_code,
    s.duration_minutes
FROM shows s
JOIN show_genres sg ON sg.show_id = s.show_id
JOIN genres g       ON g.genre_id = sg.genre_id
WHERE s.type = 'Movie'
  AND g.genre_name = 'Documentaries'
ORDER BY s.release_year DESC, s.title;


-- ----------------------------------------------------------------------------
-- Q12. Find all content without a director
-- ----------------------------------------------------------------------------
SELECT
    s.show_id,
    s.type,
    s.title,
    s.release_year,
    s.rating_code
FROM shows s
LEFT JOIN show_directors sd ON sd.show_id = s.show_id
WHERE sd.show_id IS NULL
ORDER BY s.type, s.title;


-- ----------------------------------------------------------------------------
-- Q13. Find how many Movies actor 'Salman Khan' appeared in over the last 10 years
--      (Anchored to EXTRACT(YEAR FROM MAX(date_added)) instead of CURRENT_DATE,
--       and restricted to Movies)
-- ----------------------------------------------------------------------------
WITH anchor AS (
    SELECT EXTRACT(YEAR FROM MAX(date_added))::INT AS max_year
    FROM shows
)
SELECT
    s.show_id,
    s.title,
    s.release_year,
    s.rating_code,
    s.duration_minutes,
    COUNT(*) OVER () AS total_salman_movies_last_10_yrs
FROM shows s
JOIN show_cast sc    ON sc.show_id = s.show_id
JOIN cast_members cm ON cm.cast_id = sc.cast_id
CROSS JOIN anchor a
WHERE s.type = 'Movie'
  AND cm.cast_name = 'Salman Khan'
  AND s.release_year > a.max_year - 10
ORDER BY s.release_year DESC, s.title;


-- ----------------------------------------------------------------------------
-- Q14. Find the top 10 actors who appeared in the highest number of Movies
--      produced in India
-- ----------------------------------------------------------------------------
SELECT
    cm.cast_name              AS actor,
    COUNT(DISTINCT s.show_id) AS movie_count
FROM shows s
JOIN show_countries sc ON sc.show_id = s.show_id
JOIN countries c       ON c.country_id = sc.country_id
JOIN show_cast sct     ON sct.show_id = s.show_id
JOIN cast_members cm   ON cm.cast_id = sct.cast_id
WHERE s.type = 'Movie'
  AND c.country_name = 'India'
GROUP BY cm.cast_id, cm.cast_name
ORDER BY movie_count DESC, cm.cast_name
LIMIT 10;


-- ----------------------------------------------------------------------------
-- Q15. Categorize content by presence of 'kill' or 'violence' in description
--      ('Bad' vs 'Good') and count items per category and type
-- ----------------------------------------------------------------------------
SELECT
    CASE
        WHEN description ILIKE '%kill%' OR description ILIKE '%violence%' THEN 'Bad'
        ELSE 'Good'
    END AS category,
    type,
    COUNT(*) AS content_count
FROM shows
GROUP BY 1, 2
ORDER BY type, category;


-- ============================================================================
-- PART 2: LEGACY VIEW (`netflix`) VS. NORMALIZED SCHEMA COMPARISON
-- ============================================================================
-- Proves how 3NF/BCNF normalization + ETL trimming eliminates anomalies in the
-- original flat queries from `Solutions of 15 business problems.sql`.

SELECT
    '1. Leading-space token split (United States)' AS comparison_case,
    (
        SELECT COUNT(*)
        FROM (
            SELECT UNNEST(STRING_TO_ARRAY(country, ',')) AS token
            FROM netflix
            WHERE country IS NOT NULL
        ) raw_tokens
        WHERE token = 'United States'
    ) AS legacy_count,
    (
        SELECT COUNT(*)
        FROM countries c
        JOIN show_countries sc ON sc.country_id = c.country_id
        WHERE c.country_name = 'United States'
    ) AS normalized_fixed_count,
    'Legacy UNNEST without TRIM splits "United States" and " United States"; normalized joins capture all.' AS explanation

UNION ALL

SELECT
    '2. Exact director match (Rajiv Chilaka)',
    (
        SELECT COUNT(*)
        FROM (
            SELECT UNNEST(STRING_TO_ARRAY(director, ',')) AS director_name
            FROM netflix
        ) d
        WHERE d.director_name = 'Rajiv Chilaka'
    ),
    (
        SELECT COUNT(*)
        FROM show_directors sd
        JOIN directors d ON d.director_id = sd.director_id
        WHERE d.director_name = 'Rajiv Chilaka'
    ),
    'Legacy misses co-directed entries with a leading space (" Rajiv Chilaka").'

UNION ALL

SELECT
    '3. Exact country match vs co-productions (India)',
    (
        SELECT COUNT(*)
        FROM netflix
        WHERE country = 'India'
    ),
    (
        SELECT COUNT(DISTINCT sc.show_id)
        FROM show_countries sc
        JOIN countries c ON c.country_id = sc.country_id
        WHERE c.country_name = 'India'
    ),
    'Legacy WHERE country = ''India'' misses multi-country co-productions (e.g., "India, United States").'

UNION ALL

SELECT
    '4. Documentary Movies wildcard (LIKE ''%Documentaries'')',
    (
        SELECT COUNT(*)
        FROM netflix
        WHERE listed_in LIKE '%Documentaries'
    ),
    (
        SELECT COUNT(*)
        FROM shows s
        JOIN show_genres sg ON sg.show_id = s.show_id
        JOIN genres g       ON g.genre_id = sg.genre_id
        WHERE s.type = 'Movie'
          AND g.genre_name = 'Documentaries'
    ),
    'Legacy misses rows like "Documentaries, International Movies" (missing trailing %) and omits Movie filter.'

UNION ALL

SELECT
    '5. Content added in last 5 years (CURRENT_DATE vs MAX(date_added))',
    (
        SELECT COUNT(*)
        FROM netflix
        WHERE NULLIF(TRIM(date_added), '') IS NOT NULL
          AND TO_DATE(TRIM(date_added), 'Month DD, YYYY') >= CURRENT_DATE - INTERVAL '5 years'
    ),
    (
        SELECT COUNT(*)
        FROM shows s
        WHERE s.date_added >= (
            (SELECT MAX(date_added) FROM shows) - INTERVAL '5 years'
        )::DATE
    ),
    'Legacy CURRENT_DATE returns 0 rows after 2026 because dataset ends in 2021; normalized anchors to MAX(date_added).'

UNION ALL

SELECT
    '6. Salman Khan Movies in last 10 years (CURRENT_DATE vs MAX year)',
    (
        SELECT COUNT(*)
        FROM netflix
        WHERE casts LIKE '%Salman Khan%'
          AND release_year > EXTRACT(YEAR FROM CURRENT_DATE) - 10
    ),
    (
        SELECT COUNT(*)
        FROM shows s
        JOIN show_cast sc    ON sc.show_id = s.show_id
        JOIN cast_members cm ON cm.cast_id = sc.cast_id
        WHERE s.type = 'Movie'
          AND cm.cast_name = 'Salman Khan'
          AND s.release_year > (SELECT EXTRACT(YEAR FROM MAX(date_added))::INT - 10 FROM shows)
    ),
    'Legacy anchors to CURRENT_DATE and lacks type = ''Movie'' filter; normalized anchors to dataset max year.';


-- ============================================================================
-- PART 3: ADDITIONAL VTU DBMS SYLLABUS QUERIES
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 3A. Multi-Table Joins (6 tables)
--     Top-rated Indian Drama Movies with maturity rating and user metrics
-- ----------------------------------------------------------------------------
SELECT
    s.show_id,
    s.title,
    s.release_year,
    s.rating_code,
    mr.min_age,
    s.duration_minutes,
    COUNT(ur.user_id)                  AS rating_count,
    ROUND(AVG(ur.rating)::NUMERIC, 2)  AS avg_user_rating
FROM shows s
JOIN maturity_ratings mr ON mr.rating_code = s.rating_code
JOIN show_countries sc   ON sc.show_id = s.show_id
JOIN countries c         ON c.country_id = sc.country_id
JOIN show_genres sg      ON sg.show_id = s.show_id
JOIN genres g            ON g.genre_id = sg.genre_id
JOIN user_ratings ur     ON ur.show_id = s.show_id
WHERE s.type = 'Movie'
  AND c.country_name = 'India'
  AND g.genre_name = 'Dramas'
GROUP BY
    s.show_id, s.title, s.release_year, s.rating_code, mr.min_age, s.duration_minutes
HAVING COUNT(ur.user_id) >= 2
ORDER BY avg_user_rating DESC, rating_count DESC, s.title
LIMIT 15;


-- ----------------------------------------------------------------------------
-- 3B. Correlated Subqueries
--     1) Find shows whose average user rating exceeds the average rating of
--        all shows of the SAME content type (Movie vs TV Show).
-- ----------------------------------------------------------------------------
SELECT
    mrs.show_id,
    mrs.title,
    mrs.type,
    mrs.total_ratings,
    mrs.avg_rating
FROM mv_show_rating_summary mrs
WHERE mrs.total_ratings >= 2
  AND mrs.avg_rating > (
      SELECT AVG(mrs2.avg_rating)
      FROM mv_show_rating_summary mrs2
      WHERE mrs2.type = mrs.type
        AND mrs2.avg_rating IS NOT NULL
  )
ORDER BY mrs.avg_rating DESC, mrs.total_ratings DESC
LIMIT 20;

--     2) Find users whose average rating given is strictly higher than the
--        average rating given by users from the SAME country.
SELECT
    u.user_id,
    u.username,
    c.country_name,
    COUNT(ur.show_id)                  AS ratings_given,
    ROUND(AVG(ur.rating)::NUMERIC, 2)  AS user_avg_rating
FROM users u
JOIN countries c     ON c.country_id = u.country_id
JOIN user_ratings ur ON ur.user_id = u.user_id
GROUP BY u.user_id, u.username, c.country_name, u.country_id
HAVING AVG(ur.rating) > (
    SELECT AVG(ur2.rating)
    FROM user_ratings ur2
    JOIN users u2 ON u2.user_id = ur2.user_id
    WHERE u2.country_id = u.country_id
)
ORDER BY user_avg_rating DESC, ratings_given DESC
LIMIT 15;


-- ----------------------------------------------------------------------------
-- 3C. EXISTS / NOT EXISTS & Relational Division
--     1) Simple NOT EXISTS: Shows in the catalog with zero user ratings so far
-- ----------------------------------------------------------------------------
SELECT
    s.show_id,
    s.type,
    s.title,
    s.release_year,
    s.rating_code
FROM shows s
WHERE NOT EXISTS (
    SELECT 1
    FROM user_ratings ur
    WHERE ur.show_id = s.show_id
)
ORDER BY s.release_year DESC, s.title
LIMIT 15;

--     2) Relational Division (Double NOT EXISTS):
--        Find directors who have directed shows in EVERY genre of the target
--        set {'Dramas', 'Comedies', 'International Movies'}.
WITH target_genres AS (
    SELECT genre_id, genre_name
    FROM genres
    WHERE genre_name IN ('Dramas', 'Comedies', 'International Movies')
)
SELECT
    d.director_id,
    d.director_name,
    COUNT(DISTINCT sd.show_id) AS total_titles_directed
FROM directors d
JOIN show_directors sd ON sd.director_id = d.director_id
WHERE NOT EXISTS (
    SELECT 1
    FROM target_genres tg
    WHERE NOT EXISTS (
        SELECT 1
        FROM show_directors sd2
        JOIN show_genres sg2 ON sg2.show_id = sd2.show_id
        WHERE sd2.director_id = d.director_id
          AND sg2.genre_id = tg.genre_id
    )
)
GROUP BY d.director_id, d.director_name
ORDER BY total_titles_directed DESC, d.director_name;


-- ----------------------------------------------------------------------------
-- 3D. Set Operations (UNION / INTERSECT / EXCEPT)
--     1) INTERSECT: Individuals who are BOTH directors AND cast members
-- ----------------------------------------------------------------------------
SELECT director_name AS person_name
FROM directors
INTERSECT
SELECT cast_name AS person_name
FROM cast_members
ORDER BY person_name
LIMIT 25;

--     2) EXCEPT: Genres that appear ONLY in Movies and NEVER in TV Shows
SELECT g.genre_name
FROM genres g
JOIN show_genres sg ON sg.genre_id = g.genre_id
JOIN shows s        ON s.show_id = sg.show_id
WHERE s.type = 'Movie'
EXCEPT
SELECT g.genre_name
FROM genres g
JOIN show_genres sg ON sg.genre_id = g.genre_id
JOIN shows s        ON s.show_id = sg.show_id
WHERE s.type = 'TV Show'
ORDER BY genre_name;

--     3) UNION: Combined directory of all distinct creative roles (Director / Actor)
SELECT director_name AS person_name, 'Director'::TEXT AS credit_role
FROM directors
UNION
SELECT cast_name AS person_name, 'Actor'::TEXT AS credit_role
FROM cast_members
ORDER BY person_name, credit_role
LIMIT 25;


-- ----------------------------------------------------------------------------
-- 3E. Window Functions (RANK, DENSE_RANK, ROW_NUMBER, Running Total)
--     1) Top 3 highest-rated shows per genre using DENSE_RANK & RANK
-- ----------------------------------------------------------------------------
WITH genre_show_ranks AS (
    SELECT
        g.genre_name,
        mrs.show_id,
        mrs.title,
        mrs.type,
        mrs.avg_rating,
        mrs.total_ratings,
        RANK() OVER (
            PARTITION BY g.genre_name
            ORDER BY mrs.avg_rating DESC, mrs.total_ratings DESC
        ) AS rnk,
        DENSE_RANK() OVER (
            PARTITION BY g.genre_name
            ORDER BY mrs.avg_rating DESC, mrs.total_ratings DESC
        ) AS dense_rnk
    FROM genres g
    JOIN show_genres sg             ON sg.genre_id = g.genre_id
    JOIN mv_show_rating_summary mrs ON mrs.show_id = sg.show_id
    WHERE mrs.total_ratings >= 2
      AND mrs.avg_rating IS NOT NULL
)
SELECT
    genre_name,
    show_id,
    title,
    type,
    avg_rating,
    total_ratings,
    rnk,
    dense_rnk
FROM genre_show_ranks
WHERE dense_rnk <= 3
ORDER BY genre_name, dense_rnk, title
LIMIT 30;

--     2) Yearly catalog growth with running cumulative total (SUM() OVER)
SELECT
    release_year,
    COUNT(*)                                                AS titles_released,
    SUM(COUNT(*)) OVER (ORDER BY release_year)              AS cumulative_titles,
    LAG(COUNT(*)) OVER (ORDER BY release_year)              AS prev_year_titles
FROM shows
WHERE release_year >= 2010
GROUP BY release_year
ORDER BY release_year;


-- ----------------------------------------------------------------------------
-- 3F. Stored Procedure & Explicit PL/pgSQL Cursor Demo
--     1) Explicit Cursor Function returning top N genres using OPEN/FETCH/CLOSE
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_cursor_top_genres_summary(p_top_n INT DEFAULT 5)
RETURNS TABLE (
    rank_pos      INT,
    genre_name    TEXT,
    total_titles  INT,
    avg_rating    NUMERIC
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_counter INT := 0;
    v_rec     RECORD;
    cur_genres CURSOR FOR
        SELECT
            v.genre_name::TEXT,
            v.total_titles::INT,
            v.avg_user_rating::NUMERIC
        FROM v_content_genre_analytics v
        ORDER BY v.total_titles DESC, v.genre_name;
BEGIN
    OPEN cur_genres;
    LOOP
        FETCH cur_genres INTO v_rec;
        EXIT WHEN NOT FOUND OR v_counter >= p_top_n;

        v_counter    := v_counter + 1;
        rank_pos     := v_counter;
        genre_name   := v_rec.genre_name;
        total_titles := v_rec.total_titles;
        avg_rating   := v_rec.avg_user_rating;
        RETURN NEXT;
    END LOOP;
    CLOSE cur_genres;
END;
$$;

SELECT * FROM fn_cursor_top_genres_summary(8);

--     2) Stored Procedure using an explicit cursor to refresh recommendations
--        for active users who have rated >= p_min_ratings titles
CREATE OR REPLACE PROCEDURE sp_refresh_recs_for_active_users(
    p_min_ratings INT DEFAULT 25
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_user_id  BIGINT;
    v_username TEXT;
    v_updated  INT := 0;
    cur_active_users CURSOR FOR
        SELECT u.user_id, u.username
        FROM users u
        JOIN user_ratings ur ON ur.user_id = u.user_id
        GROUP BY u.user_id, u.username
        HAVING COUNT(ur.show_id) >= p_min_ratings
        ORDER BY u.user_id;
BEGIN
    OPEN cur_active_users;
    LOOP
        FETCH cur_active_users INTO v_user_id, v_username;
        EXIT WHEN NOT FOUND;

        PERFORM refresh_user_recommendations(v_user_id, 10);
        v_updated := v_updated + 1;
        RAISE NOTICE 'Refreshed recommendations for active user "%" (id=%)', v_username, v_user_id;
    END LOOP;
    CLOSE cur_active_users;

    RAISE NOTICE 'Completed cursor-based recommendation refresh for % active users.', v_updated;
END;
$$;

CALL sp_refresh_recs_for_active_users(25);


-- ----------------------------------------------------------------------------
-- 3G. Transaction (BEGIN / SAVEPOINT / ROLLBACK / COMMIT)
--     & Concurrency (SELECT ... FOR UPDATE) Demo
--     Self-contained & idempotent: demonstrates row-level locking, savepoint
--     partial rollback, and commit while keeping `shows` clean afterward.
-- ----------------------------------------------------------------------------
BEGIN;

-- 1. Acquire a row-level exclusive lock on show 's1' (blocks concurrent writers)
SELECT show_id, title, updated_at
FROM shows
WHERE show_id = 's1'
FOR UPDATE;

-- 2. Insert a temporary show inside the transaction
INSERT INTO shows (show_id, type, title, release_year, rating_code, duration_minutes, description)
VALUES ('s_tx_demo_1', 'Movie', 'Transaction Demo Film', 2024, 'PG-13', 105, 'Temporary row for SAVEPOINT demo')
ON CONFLICT (show_id) DO NOTHING;

-- 3. Establish a savepoint
SAVEPOINT sp_after_valid_insert;

-- 4. Insert a second row that we decide to undo partially
INSERT INTO shows (show_id, type, title, release_year, rating_code, duration_minutes, description)
VALUES ('s_tx_demo_2', 'Movie', 'Unwanted Draft Film', 2024, 'PG', 90, 'Will be rolled back to savepoint')
ON CONFLICT (show_id) DO NOTHING;

-- 5. Roll back ONLY to the savepoint (undoes s_tx_demo_2, keeps s_tx_demo_1)
ROLLBACK TO SAVEPOINT sp_after_valid_insert;

-- 6. Clean up temporary demo row before committing so catalog stays at 8,807 shows
DELETE FROM shows WHERE show_id = 's_tx_demo_1';

COMMIT;

-- Verify no leftover demo rows remain (audit_log still retains the audit trail)
SELECT
    (SELECT COUNT(*) FROM shows WHERE show_id LIKE 's_tx_demo%') AS leftover_demo_rows,
    (SELECT COUNT(*) FROM audit_log WHERE row_key LIKE 's_tx_demo%') AS logged_demo_audit_events;


/*
-- ============================================================================
-- OPTIONAL TWO-SESSION CONCURRENCY TEST (Run in two separate SQL sessions)
-- ============================================================================
-- Session A:
--   BEGIN;
--   SELECT show_id, title, rating_code FROM shows WHERE show_id = 's1' FOR UPDATE;
--   -- (Keep Session A open before COMMIT)
--
-- Session B (while Session A holds the lock):
--   BEGIN;
--   SELECT show_id, title, rating_code FROM shows WHERE show_id = 's1' FOR UPDATE NOWAIT;
--   -- Expected in Session B: ERROR: could not obtain lock on row in relation "shows"
--   ROLLBACK;
--
-- Session A:
--   COMMIT;
*/
