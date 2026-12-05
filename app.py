import os
from functools import wraps
from typing import Optional
from urllib.parse import urlparse

import psycopg2
import psycopg2.extras
from dotenv import load_dotenv
from flask import Flask, flash, g, redirect, render_template, request, session, url_for
from werkzeug.security import check_password_hash

load_dotenv()

app = Flask(__name__)
app.secret_key = os.getenv("SECRET_KEY", "dev-netflix-dbms-secret-key")


def get_database_url() -> str:
    dsn = os.getenv("DATABASE_URL", "").strip()
    if not dsn:
        raise RuntimeError(
            "DATABASE_URL is not set. Copy .env.example to .env and set your Supabase PostgreSQL URI."
        )
    return dsn


def get_db():
    """Open a per-request PostgreSQL connection with SSL for Supabase."""
    if "db" not in g:
        dsn = get_database_url()
        parsed = urlparse(dsn)
        connect_kwargs = {}
        if "sslmode=" not in dsn and parsed.hostname not in ("localhost", "127.0.0.1", None):
            connect_kwargs["sslmode"] = "require"
        g.db = psycopg2.connect(dsn, **connect_kwargs)
    return g.db


@app.teardown_appcontext
def close_db(exception=None):
    db = g.pop("db", None)
    if db is not None:
        db.close()


def set_audit_actor(cur) -> None:
    """Attach the logged-in Flask username so audit_log.changed_by reflects the app user."""
    username = session.get("username")
    if username:
        cur.execute("SELECT set_config('app.current_user', %s, true);", (username,))


def format_db_error(err: psycopg2.Error) -> str:
    """Convert PostgreSQL / trigger / check constraint errors into friendly UI messages."""
    pgcode = getattr(err, "pgcode", None)
    diag = getattr(err, "diag", None)
    constraint = getattr(diag, "constraint_name", None) if diag else None
    primary = getattr(diag, "message_primary", None) if diag else None
    hint = getattr(diag, "message_hint", None) if diag else None
    col = getattr(diag, "column_name", None) if diag else None

    if pgcode == "23514":  # CHECK constraint or ERRCODE = 'check_violation' trigger
        if constraint == "chk_shows_type_consistency":
            return (
                "Type consistency rule violated (chk_shows_type_consistency): "
                "A Movie must have Duration (mins) and leave Seasons blank; "
                "a TV Show must have Seasons and leave Duration (mins) blank."
            )
        if primary:
            msg = f"Validation rule rejected this change: {primary}"
            if hint:
                msg += f" ({hint})"
            return msg
        return f"Check constraint violated ({constraint or 'unknown constraint'})."

    if pgcode == "23505":
        return (
            f"Duplicate record ({constraint or 'unique key'}): "
            "a row with this ID or unique value already exists."
        )

    if pgcode == "23503":
        if constraint:
            return (
                f"Referential integrity error ({constraint}): "
                "the referenced record does not exist or is still in use."
            )
        return "Referential integrity error: referenced record not found or still in use."

    if pgcode == "23502":
        return f"Missing required value: '{col or 'required field'}' cannot be blank."

    if pgcode == "22001":
        return "Input exceeds column length limit (for example, show_id is limited to 10 characters)."

    if pgcode == "22P02":
        return "Invalid data format: please check numeric or date values."

    return f"Database error ({pgcode or 'SQL'}): {primary or str(err).strip()}"


def login_required(view):
    @wraps(view)
    def wrapped(*args, **kwargs):
        if "user_id" not in session:
            flash("Please sign in to access the Netflix DBMS portal.", "warning")
            return redirect(url_for("login"))
        return view(*args, **kwargs)

    return wrapped


def admin_required(view):
    @wraps(view)
    def wrapped(*args, **kwargs):
        if "user_id" not in session:
            flash("Please sign in first.", "warning")
            return redirect(url_for("login"))
        if session.get("role") != "admin":
            flash("Admin privileges are required for catalog modifications.", "danger")
            return redirect(url_for("shows"))
        return view(*args, **kwargs)

    return wrapped


def parse_optional_int(raw_val: Optional[str]) -> Optional[int]:
    if raw_val is None:
        return None
    stripped = raw_val.strip()
    if stripped == "":
        return None
    return int(stripped)


@app.route("/")
def index():
    if "user_id" in session:
        return redirect(url_for("dashboard"))
    return redirect(url_for("login"))


@app.route("/login", methods=["GET", "POST"])
def login():
    if request.method == "POST":
        username = request.form.get("username", "").strip()
        password = request.form.get("password", "")

        if not username or not password:
            flash("Username and password are required.", "warning")
            return render_template("login.html")

        try:
            conn = get_db()
            with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
                cur.execute(
                    """
                    SELECT
                        u.user_id,
                        u.username,
                        u.email,
                        u.password_hash,
                        u.role,
                        u.date_of_birth,
                        EXTRACT(YEAR FROM age(CURRENT_DATE, u.date_of_birth))::INT AS age_years,
                        c.country_name
                    FROM users u
                    LEFT JOIN countries c ON c.country_id = u.country_id
                    WHERE u.username = %s;
                    """,
                    (username,),
                )
                user = cur.fetchone()
        except psycopg2.Error as err:
            flash(format_db_error(err), "danger")
            return render_template("login.html")

        if user and check_password_hash(user["password_hash"], password):
            session.clear()
            session["user_id"] = user["user_id"]
            session["username"] = user["username"]
            session["role"] = user["role"]
            session["age_years"] = user["age_years"]
            session["country_name"] = user["country_name"] or "Global"
            flash(f"Signed in as {user['username']} ({user['role']}).", "success")
            return redirect(url_for("dashboard"))

        flash("Invalid username or password.", "danger")

    return render_template("login.html")


@app.route("/logout")
def logout():
    session.clear()
    flash("You have been signed out.", "info")
    return redirect(url_for("login"))


@app.route("/dashboard")
@login_required
def dashboard():
    conn = get_db()
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(
            """
            SELECT
                (SELECT COUNT(*) FROM shows) AS total_shows,
                (SELECT COUNT(*) FROM shows WHERE type = 'Movie') AS total_movies,
                (SELECT COUNT(*) FROM shows WHERE type = 'TV Show') AS total_tv_shows,
                (SELECT COUNT(*) FROM users) AS total_users,
                (SELECT COUNT(*) FROM user_ratings) AS total_ratings,
                (SELECT COUNT(*) FROM user_recommendations WHERE user_id = %s) AS my_recs,
                (SELECT COUNT(*) FROM user_ratings WHERE user_id = %s) AS my_ratings;
            """,
            (session["user_id"], session["user_id"]),
        )
        stats = cur.fetchone()

        cur.execute(
            """
            SELECT
                show_id, title, type, release_year, rating_code, min_age,
                total_ratings, avg_rating, rank_within_type
            FROM v_top_rated_shows
            ORDER BY avg_rating DESC, total_ratings DESC, title
            LIMIT 10;
            """
        )
        top_shows = cur.fetchall()

        cur.execute(
            """
            SELECT
                genre_name, total_titles, movie_count, tv_show_count,
                avg_user_rating, catalog_coverage_pct
            FROM v_content_genre_analytics
            ORDER BY total_titles DESC, genre_name
            LIMIT 10;
            """
        )
        genre_stats = cur.fetchall()

    return render_template(
        "dashboard.html",
        stats=stats,
        top_shows=top_shows,
        genre_stats=genre_stats,
    )


@app.route("/shows")
@login_required
def shows():
    q = request.args.get("q", "").strip()
    show_type = request.args.get("type", "").strip()
    rating_code = request.args.get("rating", "").strip()
    genre = request.args.get("genre", "").strip()
    only_mine = request.args.get("mine", "") == "1"
    page = max(request.args.get("page", 1, type=int), 1)
    per_page = 18
    offset = (page - 1) * per_page

    where_clauses = []
    params = []

    if q:
        where_clauses.append("(v.title ILIKE %s OR v.directors ILIKE %s OR v.show_id ILIKE %s)")
        like_q = f"%{q}%"
        params.extend([like_q, like_q, like_q])
    if show_type in ("Movie", "TV Show"):
        where_clauses.append("v.type = %s")
        params.append(show_type)
    if rating_code:
        where_clauses.append("v.rating_code = %s")
        params.append(rating_code)
    if genre:
        where_clauses.append("v.genres ILIKE %s")
        params.append(f"%{genre}%")
    if only_mine:
        where_clauses.append("ur_me.user_id IS NOT NULL")

    where_sql = f"WHERE {' AND '.join(where_clauses)}" if where_clauses else ""

    conn = get_db()
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(
            f"""
            SELECT COUNT(*) AS cnt
            FROM v_show_catalog v
            LEFT JOIN user_ratings ur_me
              ON ur_me.show_id = v.show_id
             AND ur_me.user_id = %s
            {where_sql};
            """,
            [session["user_id"], *params],
        )
        total_count = cur.fetchone()["cnt"]
        total_pages = max((total_count + per_page - 1) // per_page, 1)

        cur.execute(
            f"""
            SELECT
                v.show_id,
                v.type,
                v.title,
                v.release_year,
                v.date_added,
                v.rating_code,
                v.min_age,
                v.duration_minutes,
                v.seasons,
                v.genres,
                v.countries,
                v.directors,
                v.total_ratings,
                v.avg_rating,
                v.description,
                ur_me.rating AS my_rating,
                ur_me.review AS my_review
            FROM v_show_catalog v
            LEFT JOIN user_ratings ur_me
              ON ur_me.show_id = v.show_id
             AND ur_me.user_id = %s
            {where_sql}
            ORDER BY v.total_ratings DESC, v.avg_rating DESC NULLS LAST, v.release_year DESC, v.title
            LIMIT %s OFFSET %s;
            """,
            [session["user_id"], *params, per_page, offset],
        )
        show_rows = cur.fetchall()

        cur.execute("SELECT rating_code, min_age, description FROM maturity_ratings ORDER BY min_age NULLS LAST, rating_code;")
        maturity_options = cur.fetchall()

        cur.execute("SELECT genre_id, genre_name FROM genres ORDER BY genre_name;")
        genre_options = cur.fetchall()

    return render_template(
        "shows.html",
        shows=show_rows,
        maturity_options=maturity_options,
        genre_options=genre_options,
        filters={
            "q": q,
            "type": show_type,
            "rating": rating_code,
            "genre": genre,
            "mine": only_mine,
        },
        page=page,
        total_pages=total_pages,
        total_count=total_count,
    )


@app.route("/shows/create", methods=["POST"])
@admin_required
def create_show():
    show_id = request.form.get("show_id", "").strip()
    show_type = request.form.get("type", "").strip()
    title = request.form.get("title", "").strip()
    rating_code = request.form.get("rating_code", "").strip() or None
    description = request.form.get("description", "").strip() or None
    date_added = request.form.get("date_added", "").strip() or None
    genre_id_raw = request.form.get("genre_id", "").strip()

    try:
        release_year = parse_optional_int(request.form.get("release_year"))
        duration_minutes = parse_optional_int(request.form.get("duration_minutes"))
        seasons = parse_optional_int(request.form.get("seasons"))
        genre_id = parse_optional_int(genre_id_raw)
    except ValueError:
        flash("Release year, duration, and seasons must be valid integers.", "danger")
        return redirect(url_for("shows"))

    if not show_id or not title or show_type not in ("Movie", "TV Show"):
        flash("Show ID, valid Type (Movie/TV Show), and Title are required.", "warning")
        return redirect(url_for("shows"))

    conn = get_db()
    try:
        with conn.cursor() as cur:
            set_audit_actor(cur)
            cur.execute(
                """
                INSERT INTO shows (
                    show_id, type, title, release_year, date_added,
                    rating_code, duration_minutes, seasons, description
                )
                VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s);
                """,
                (
                    show_id,
                    show_type,
                    title,
                    release_year,
                    date_added,
                    rating_code,
                    duration_minutes,
                    seasons,
                    description,
                ),
            )
            if genre_id is not None:
                cur.execute(
                    "INSERT INTO show_genres (show_id, genre_id) VALUES (%s, %s) ON CONFLICT DO NOTHING;",
                    (show_id, genre_id),
                )
        conn.commit()
        flash(f"Created show '{title}' ({show_id}) and logged to audit_log.", "success")
    except psycopg2.Error as err:
        conn.rollback()
        flash(format_db_error(err), "danger")

    return redirect(url_for("shows", q=show_id))


@app.route("/shows/<show_id>/update", methods=["POST"])
@admin_required
def update_show(show_id: str):
    show_type = request.form.get("type", "").strip()
    title = request.form.get("title", "").strip()
    rating_code = request.form.get("rating_code", "").strip() or None
    description = request.form.get("description", "").strip() or None

    try:
        release_year = parse_optional_int(request.form.get("release_year"))
        duration_minutes = parse_optional_int(request.form.get("duration_minutes"))
        seasons = parse_optional_int(request.form.get("seasons"))
    except ValueError:
        flash("Release year, duration, and seasons must be valid integers.", "danger")
        return redirect(url_for("shows"))

    if not title or show_type not in ("Movie", "TV Show"):
        flash("Title and valid Type are required.", "warning")
        return redirect(url_for("shows"))

    conn = get_db()
    try:
        with conn.cursor() as cur:
            set_audit_actor(cur)
            cur.execute(
                """
                UPDATE shows
                   SET type = %s,
                       title = %s,
                       release_year = %s,
                       rating_code = %s,
                       duration_minutes = %s,
                       seasons = %s,
                       description = %s
                 WHERE show_id = %s;
                """,
                (
                    show_type,
                    title,
                    release_year,
                    rating_code,
                    duration_minutes,
                    seasons,
                    description,
                    show_id,
                ),
            )
            if cur.rowcount == 0:
                conn.rollback()
                flash(f"Show '{show_id}' not found.", "warning")
                return redirect(url_for("shows"))
        conn.commit()
        flash(f"Updated '{title}' ({show_id}); updated_at & audit_log refreshed via triggers.", "success")
    except psycopg2.Error as err:
        conn.rollback()
        flash(format_db_error(err), "danger")

    return redirect(url_for("shows", q=show_id))


@app.route("/shows/<show_id>/delete", methods=["POST"])
@admin_required
def delete_show(show_id: str):
    conn = get_db()
    try:
        with conn.cursor() as cur:
            set_audit_actor(cur)
            cur.execute("DELETE FROM shows WHERE show_id = %s;", (show_id,))
            if cur.rowcount == 0:
                conn.rollback()
                flash(f"Show '{show_id}' not found.", "warning")
                return redirect(url_for("shows"))
        conn.commit()
        flash(f"Deleted show '{show_id}' and recorded snapshot in audit_log.", "info")
    except psycopg2.Error as err:
        conn.rollback()
        flash(format_db_error(err), "danger")

    return redirect(url_for("shows"))


@app.route("/ratings/<show_id>", methods=["POST"])
@login_required
def upsert_rating(show_id: str):
    review = request.form.get("review", "").strip() or None
    try:
        rating_val = int(request.form.get("rating", ""))
    except ValueError:
        flash("Please choose a valid numeric rating (1–5).", "warning")
        return redirect(request.referrer or url_for("shows"))

    conn = get_db()
    try:
        with conn.cursor() as cur:
            set_audit_actor(cur)
            cur.execute(
                """
                INSERT INTO user_ratings (user_id, show_id, rating, review, rated_at)
                VALUES (%s, %s, %s, %s, NOW())
                ON CONFLICT (user_id, show_id) DO UPDATE
                    SET rating = EXCLUDED.rating,
                        review = EXCLUDED.review,
                        rated_at = NOW();
                """,
                (session["user_id"], show_id, rating_val, review),
            )
        conn.commit()
        flash("Rating saved! Summary view and audit log updated automatically.", "success")
    except psycopg2.Error as err:
        conn.rollback()
        flash(format_db_error(err), "danger")

    return redirect(request.referrer or url_for("shows"))


@app.route("/ratings/<show_id>/delete", methods=["POST"])
@login_required
def delete_rating(show_id: str):
    conn = get_db()
    try:
        with conn.cursor() as cur:
            set_audit_actor(cur)
            cur.execute(
                "DELETE FROM user_ratings WHERE user_id = %s AND show_id = %s;",
                (session["user_id"], show_id),
            )
        conn.commit()
        flash("Your rating was removed.", "info")
    except psycopg2.Error as err:
        conn.rollback()
        flash(format_db_error(err), "danger")

    return redirect(request.referrer or url_for("shows"))


@app.route("/recommendations")
@login_required
def recommendations():
    selected_genre = request.args.get("genre", "").strip()
    conn = get_db()
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(
            """
            SELECT DISTINCT genre_name
            FROM v_genre_recommendations
            WHERE user_id = %s
            ORDER BY genre_name;
            """,
            (session["user_id"],),
        )
        available_genres = [row["genre_name"] for row in cur.fetchall()]

        if selected_genre:
            cur.execute(
                """
                SELECT
                    show_id,
                    title,
                    type,
                    release_year,
                    rating_code,
                    min_age,
                    score,
                    reason,
                    generated_at,
                    genre_name AS genres,
                    genre_rec_rank
                FROM v_genre_recommendations
                WHERE user_id = %s
                  AND genre_name = %s
                ORDER BY genre_rec_rank ASC, score DESC;
                """,
                (session["user_id"], selected_genre),
            )
        else:
            cur.execute(
                """
                SELECT
                    show_id,
                    title,
                    type,
                    release_year,
                    rating_code,
                    min_age,
                    score,
                    reason,
                    generated_at,
                    STRING_AGG(DISTINCT genre_name, ', ' ORDER BY genre_name) AS genres,
                    NULL::INT AS genre_rec_rank
                FROM v_genre_recommendations
                WHERE user_id = %s
                GROUP BY
                    show_id, title, type, release_year, rating_code, min_age,
                    score, reason, generated_at
                ORDER BY score DESC, release_year DESC, title;
                """,
                (session["user_id"],),
            )
        recs = cur.fetchall()

    return render_template(
        "recommendations.html",
        recommendations=recs,
        available_genres=available_genres,
        selected_genre=selected_genre,
    )


@app.route("/recommendations/refresh", methods=["POST"])
@login_required
def refresh_recommendations():
    conn = get_db()
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT refresh_user_recommendations(%s);", (session["user_id"],))
            rec_count = cur.fetchone()[0]
        conn.commit()
        flash(f"Generated {rec_count} personalized, age-appropriate recommendations.", "success")
    except psycopg2.Error as err:
        conn.rollback()
        flash(format_db_error(err), "danger")

    return redirect(url_for("recommendations"))


@app.route("/audit-log")
@login_required
def audit_log():
    table_filter = request.args.get("table", "").strip()
    op_filter = request.args.get("op", "").strip()

    where_clauses = []
    params = []
    if table_filter in ("shows", "user_ratings"):
        where_clauses.append("table_name = %s")
        params.append(table_filter)
    if op_filter in ("INSERT", "UPDATE", "DELETE"):
        where_clauses.append("operation = %s")
        params.append(op_filter)

    where_sql = f"WHERE {' AND '.join(where_clauses)}" if where_clauses else ""

    conn = get_db()
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(
            f"""
            SELECT
                audit_id,
                table_name,
                operation,
                row_key,
                old_data,
                new_data,
                changed_by,
                changed_at
            FROM audit_log
            {where_sql}
            ORDER BY audit_id DESC
            LIMIT 50;
            """,
            params,
        )
        logs = cur.fetchall()

    return render_template(
        "audit_log.html",
        logs=logs,
        table_filter=table_filter,
        op_filter=op_filter,
    )


if __name__ == "__main__":
    app.run(debug=True, host="127.0.0.1", port=5000)
