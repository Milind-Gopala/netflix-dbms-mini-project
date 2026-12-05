-- =====================================================================
--  NETFLIX DATA ANALYSIS & RECOMMENDATION SYSTEM
--  File 2 of 4 : seed_synthetic_data.sql
--  Target      : PostgreSQL 15+ (Supabase) - no superuser, no extensions
-- =====================================================================
--  IMPORTANT FOR THE REPORT
--  The Netflix CSV contains NO viewer data. Everything inserted by this
--  file (users, user_ratings) is SYNTHETIC, generated with random()
--  under a fixed seed. State this clearly in the report (Abstract,
--  Section 1.5 Limitations, Section 4.2). All e-mail addresses use the
--  reserved domain example.com, so no real person is represented.
--
--  RUN ORDER
--    1. schema.sql has been run and migrate_netflix_raw() completed.
--    2. Run this whole file (it only CREATES a function).
--    3. Run:  SELECT * FROM seed_synthetic_data();
--    4. Then run views_triggers_assertions.sql
--       (so audit triggers do not log the bulk seed).
--
--  DEMO LOGIN ACCOUNTS (for the Flask front end)
--    admin     / Admin@123    role = admin
--    kid_demo  / Viewer@123   role = viewer, aged 10  (for the
--                             age-restriction trigger demo)
--    every other synthetic viewer shares the password  Viewer@123
--    (hashes are werkzeug pbkdf2:sha256, so Flask's check_password_hash
--     verifies them directly). Change these before any real deployment.
--
--  WHAT IS GENERATED (default: 1 admin + kid_demo + 198 viewers = 200)
--    * users: Indian and international names, weighted countries, and a
--      realistic age spread (about 20% under 18) so age rules can fire.
--    * every viewer gets 3 favourite genres from the 15 most common.
--    * each show gets a hidden popularity (very heavy-tailed: a few hundred
--      shows get most ratings, like a real catalogue) and a quality score.
--    * ratings: each viewer rates 6-70 shows (avg about 30), chosen by
--      weighted sampling - popular shows and favourite-genre shows are
--      more likely. Rating = quality + genre bonus + user bias + noise,
--      clipped to 1..5. About 25% carry a short review.
--    * the age rule is respected: nobody rates a title whose min_age
--      exceeds their age (same formula the trigger will use).
--    * user_recommendations is NOT filled here: it is produced by the
--      recommendation function in views_triggers_assertions.sql.
--
--  Re-running: if user 'admin' already exists nothing is inserted.
--  To start over:   DELETE FROM users;   (ratings cascade), then re-run.
--  Reproducible: setseed(0.2026) fixes the random sequence, so results
--  are the same on repeated runs given identical data and plan.
-- =====================================================================

CREATE OR REPLACE FUNCTION seed_synthetic_data(p_viewers INT DEFAULT 198)
RETURNS TABLE (metric TEXT, value NUMERIC)
LANGUAGE plpgsql
AS $fn$
DECLARE
    v_admin_hash  CONSTANT TEXT := 'pbkdf2:sha256:1000000$U3KKyEdEh9sg2cTH$1f148b55b83d1cdc6b000e9dbd60ca017e83380201d1cede97e5426fa074e835';
    v_viewer_hash CONSTANT TEXT := 'pbkdf2:sha256:1000000$sIFUEmp78x0S4NHg$29476817e52b220fd7b5d3edd513ba7402a5e7adc371abc35d970cca9d838df6';

    v_first TEXT[] := ARRAY['Aarav','Vivaan','Aditya','Ananya','Diya','Ishaan','Kavya','Meera','Rohan','Saanvi',
                            'Arjun','Priya','Neha','Rahul','Sneha','Karthik','Divya','Vikram','Pooja','Siddharth',
                            'Emma','Liam','Olivia','Noah','Sophia','Lucas','Mia','Ethan','Isabella','Mateo',
                            'Chloe','Hiro','Yuki','Amara','Omar','Fatima','Carlos','Lena','Oliver','Zara'];
    v_last  TEXT[] := ARRAY['Sharma','Patel','Reddy','Iyer','Nair','Gupta','Singh','Kumar','Rao','Mehta',
                            'Joshi','Das','Smith','Johnson','Brown','Garcia','Martinez','Tanaka','Kim','Silva',
                            'Muller','Dubois','Rossi','Wilson','Taylor','Anderson','Lee','Khan','Ali','Fernandez'];
    v_pos   TEXT[] := ARRAY['Loved it, would watch again.','Great story and acting.','Binge-worthy, finished it in one sitting.',
                            'Beautifully made.','Highly recommended.','Exactly what I was in the mood for.',
                            'Surprisingly good!','A real gem.'];
    v_mid   TEXT[] := ARRAY['Decent, but nothing special.','Good in parts, slow in others.','Okay for a weekend watch.',
                            'Had potential, uneven execution.','Average.'];
    v_neg   TEXT[] := ARRAY['Could not get into it.','Disappointing.','Predictable and dull.',
                            'Not worth the time.','Did not live up to the hype.'];
BEGIN
    IF EXISTS (SELECT 1 FROM users WHERE username = 'admin') THEN
        RAISE NOTICE 'Synthetic data already present - nothing inserted. To re-seed: DELETE FROM users; then call again.';
    ELSIF NOT EXISTS (SELECT 1 FROM shows) THEN
        RAISE EXCEPTION 'shows is empty - run migrate_netflix_raw() first.';
    ELSE
        PERFORM setseed(0.2026);

        -- ---------------------------------------------------------
        -- 1. Weighted country pool (names must exist in countries)
        -- ---------------------------------------------------------
        CREATE TEMP TABLE _seed_country_w ON COMMIT DROP AS
        SELECT c.country_id, w.w
        FROM (VALUES ('India',28),('United States',24),('United Kingdom',8),('Canada',4),
                     ('Australia',3),('Germany',3),('France',3),('Japan',3),('Brazil',3),
                     ('Mexico',3),('South Korea',3),('Spain',2),('Italy',2),('Singapore',2),
                     ('United Arab Emirates',2),('Indonesia',2),('Nigeria',1),('South Africa',1)
             ) AS w(name, w)
        JOIN countries c ON c.country_name = w.name;

        -- ---------------------------------------------------------
        -- 2. Users: admin, a fixed child account, and random viewers
        -- ---------------------------------------------------------
        INSERT INTO users (username, email, password_hash, role, date_of_birth, country_id, created_at)
        VALUES ('admin', 'admin@example.com', v_admin_hash, 'admin', DATE '1990-01-15',
                (SELECT country_id FROM countries WHERE country_name = 'India'),
                now() - INTERVAL '700 days'),
               ('kid_demo', 'kid.demo@example.com', v_viewer_hash, 'viewer',
                (CURRENT_DATE - INTERVAL '10 years')::DATE,
                (SELECT country_id FROM countries WHERE country_name = 'India'),
                now() - INTERVAL '420 days');

        -- one row per viewer with its own random draws (materialised so
        -- each draw is evaluated exactly once)
        CREATE TEMP TABLE _seed_u ON COMMIT DROP AS
        SELECT n, random() AS r_age, random() AS r_yr, random() AS r_fn, random() AS r_ln
        FROM generate_series(1, p_viewers) AS n;

        CREATE TEMP TABLE _seed_u_country ON COMMIT DROP AS
        SELECT DISTINCT ON (u.n) u.n, c.country_id
        FROM _seed_u u CROSS JOIN _seed_country_w c
        ORDER BY u.n, -ln(random()) / c.w;           -- weighted random pick

        INSERT INTO users (username, email, password_hash, role, date_of_birth, country_id, created_at)
        SELECT lower(nm.f || '.' || nm.l) || u.n,
               lower(nm.f || '.' || nm.l) || u.n || '@example.com',
               v_viewer_hash,
               'viewer',
               (CURRENT_DATE - make_interval(years => ag.age))::DATE - floor(random() * 364)::INT,
               uc.country_id,
               now() - (400 + random() * 300) * INTERVAL '1 day'
        FROM _seed_u u
        JOIN _seed_u_country uc ON uc.n = u.n
        CROSS JOIN LATERAL (SELECT
              v_first[1 + floor(u.r_fn * array_length(v_first, 1))::INT] AS f,
              v_last [1 + floor(u.r_ln * array_length(v_last , 1))::INT] AS l) nm
        CROSS JOIN LATERAL (SELECT
              CASE WHEN u.r_age < 0.07 THEN  8 + floor(u.r_yr *  5)::INT   -- 8-12   child
                   WHEN u.r_age < 0.17 THEN 13 + floor(u.r_yr *  4)::INT   -- 13-16  teen
                   WHEN u.r_age < 0.60 THEN 17 + floor(u.r_yr * 14)::INT   -- 17-30
                   WHEN u.r_age < 0.88 THEN 31 + floor(u.r_yr * 20)::INT   -- 31-50
                   ELSE                     51 + floor(u.r_yr * 20)::INT   -- 51-70
              END AS age) ag
        ORDER BY u.n;

        -- ---------------------------------------------------------
        -- 3. Viewer tastes: 3 favourite genres out of the 15 largest
        -- ---------------------------------------------------------
        CREATE TEMP TABLE _seed_top_genres ON COMMIT DROP AS
        SELECT sg.genre_id
        FROM show_genres sg
        GROUP BY sg.genre_id
        ORDER BY COUNT(*) DESC
        LIMIT 15;

        CREATE TEMP TABLE _seed_pref ON COMMIT DROP AS
        SELECT user_id, genre_id
        FROM (SELECT u.user_id, t.genre_id,
                     ROW_NUMBER() OVER (PARTITION BY u.user_id ORDER BY random()) AS rn
              FROM users u CROSS JOIN _seed_top_genres t
              WHERE u.role = 'viewer') x
        WHERE rn <= 3;

        CREATE TEMP TABLE _seed_match ON COMMIT DROP AS
        SELECT DISTINCT p.user_id, sg.show_id
        FROM _seed_pref p JOIN show_genres sg ON sg.genre_id = p.genre_id;

        -- per-viewer generosity bias and activity level (skewed: few power users)
        CREATE TEMP TABLE _seed_user_cfg ON COMMIT DROP AS
        SELECT user_id,
               (random() - 0.5) * 0.8                                AS bias,
               LEAST(70, 6 + floor(-ln(1 - random()) * 24)::INT)     AS n_rate
        FROM users WHERE role = 'viewer';

        -- hidden show attributes: heavy-tailed popularity, bell-shaped quality
        CREATE TEMP TABLE _seed_show_attr ON COMMIT DROP AS
        SELECT show_id,
               power(random(), 10) + 0.001                                           AS pop,
               LEAST(5, GREATEST(1.0, 3.4 + (random() + random() + random() - 1.5) * 1.0)) AS quality
        FROM shows;

        -- ---------------------------------------------------------
        -- 4. Weighted sampling WITHOUT replacement (Efraimidis-Spirakis):
        --    smallest  -ln(U)/weight  wins.  Age-eligible shows only.
        -- ---------------------------------------------------------
        CREATE TEMP TABLE _seed_pick ON COMMIT DROP AS
        SELECT user_id, show_id, quality, matched, bias
        FROM (
            SELECT u.user_id, a.show_id, a.quality, c.bias, c.n_rate,
                   (m.show_id IS NOT NULL) AS matched,
                   ROW_NUMBER() OVER (
                       PARTITION BY u.user_id
                       ORDER BY -ln(random()) / (a.pop * (1 + 4 * (m.show_id IS NOT NULL)::INT))
                   ) AS rn
            FROM users u
            JOIN _seed_user_cfg c  ON c.user_id = u.user_id
            CROSS JOIN _seed_show_attr a
            JOIN shows s           ON s.show_id = a.show_id
            LEFT JOIN maturity_ratings mr ON mr.rating_code = s.rating_code
            LEFT JOIN _seed_match m       ON m.user_id = u.user_id AND m.show_id = a.show_id
            WHERE u.role = 'viewer'
              AND EXTRACT(YEAR FROM age(CURRENT_DATE, u.date_of_birth)) >= COALESCE(mr.min_age, 0)
        ) z
        WHERE rn <= n_rate;

        -- ---------------------------------------------------------
        -- 5. Ratings (+ occasional short review)
        -- ---------------------------------------------------------
        INSERT INTO user_ratings (user_id, show_id, rating, review, rated_at)
        SELECT q.user_id, q.show_id, q.r,
               CASE WHEN random() < 0.25 THEN
                    CASE WHEN q.r >= 4 THEN v_pos[1 + floor(random() * array_length(v_pos, 1))::INT]
                         WHEN q.r = 3  THEN v_mid[1 + floor(random() * array_length(v_mid, 1))::INT]
                         ELSE               v_neg[1 + floor(random() * array_length(v_neg, 1))::INT]
                    END
               END,
               now() - random() * INTERVAL '395 days'
        FROM (SELECT p.user_id, p.show_id,
                     LEAST(5, GREATEST(1, ROUND(
                         p.quality + CASE WHEN p.matched THEN 0.6 ELSE -0.1 END
                         + p.bias + (random() + random() - 1) * 1.1)))::SMALLINT AS r
              FROM _seed_pick p) q;
    END IF;

    -- ---------------------------------------------------------
    -- 6. Summary / sanity report (also shown when already seeded)
    -- ---------------------------------------------------------
    RETURN QUERY
              SELECT 'users (total)'::TEXT,                  COUNT(*)::NUMERIC FROM users
    UNION ALL SELECT 'users: admin',                         COUNT(*)::NUMERIC FROM users WHERE role = 'admin'
    UNION ALL SELECT 'users: viewers',                       COUNT(*)::NUMERIC FROM users WHERE role = 'viewer'
    UNION ALL SELECT 'users: minors (under 18)',             COUNT(*)::NUMERIC FROM users
                      WHERE EXTRACT(YEAR FROM age(CURRENT_DATE, date_of_birth)) < 18
    UNION ALL SELECT 'user_ratings (total)',                 COUNT(*)::NUMERIC FROM user_ratings
    UNION ALL SELECT 'average rating',                       ROUND(AVG(rating), 2) FROM user_ratings
    UNION ALL SELECT 'distinct shows rated',                 COUNT(DISTINCT show_id)::NUMERIC FROM user_ratings
    UNION ALL SELECT 'shows with >= 5 ratings',              COUNT(*)::NUMERIC FROM
                      (SELECT show_id FROM user_ratings GROUP BY show_id HAVING COUNT(*) >= 5) t
    UNION ALL SELECT 'max ratings on a single show',         COALESCE(MAX(c), 0)::NUMERIC FROM
                      (SELECT COUNT(*) AS c FROM user_ratings GROUP BY show_id) t
    UNION ALL SELECT 'viewers with no ratings',              COUNT(*)::NUMERIC FROM users u
                      WHERE u.role = 'viewer'
                        AND NOT EXISTS (SELECT 1 FROM user_ratings r WHERE r.user_id = u.user_id)
    UNION ALL SELECT 'age-rule violations (must be 0)',      COUNT(*)::NUMERIC FROM user_ratings r
                      JOIN users u            ON u.user_id = r.user_id
                      JOIN shows s            ON s.show_id = r.show_id
                      JOIN maturity_ratings m ON m.rating_code = s.rating_code
                      WHERE EXTRACT(YEAR FROM age(CURRENT_DATE, u.date_of_birth)) < m.min_age;
END;
$fn$;

-- After creating the function, run:
--   SELECT * FROM seed_synthetic_data();
