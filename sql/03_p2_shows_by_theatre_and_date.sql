-- =====================================================================
-- P2: all shows at a given theatre on a given date, with show timings.
-- Run after 01_schema.sql and 02_seed.sql.
-- =====================================================================
USE bookmyshow;

-- Inputs. The seed creates shows for today .. today+6, so the default
-- below (tomorrow) always has data. Replace with a literal such as
-- '2026-11-29' if you prefer.
SET @theatre_id = 1;
SET @show_date  = CURDATE() + INTERVAL 1 DAY;

-- ---------------------------------------------------------------------
-- P2 (main answer): one row per show
-- ---------------------------------------------------------------------
-- The date filter is a half-open range on start_time, not DATE(start_time) = ?,
-- so MySQL can range-scan uk_show_screen_start (screen_id, start_time)
-- for each of the theatre's screens instead of scanning every show.
SELECT
    ms.show_id,
    m.title                                   AS movie,
    m.certificate,
    l.name                                    AS language,
    f.name                                    AS format,
    sc.name                                   AS screen,
    TIME_FORMAT(ms.start_time, '%h:%i %p')    AS show_time,
    TIME_FORMAT(ms.end_time,   '%h:%i %p')    AS ends_at
FROM screen sc
JOIN movie_show  ms ON ms.screen_id  = sc.screen_id
JOIN movie       m  ON m.movie_id    = ms.movie_id
JOIN language    l  ON l.language_id = ms.language_id
JOIN format f  ON f.format_id   = ms.format_id
WHERE sc.theatre_id  = @theatre_id
  AND ms.start_time >= @show_date
  AND ms.start_time <  @show_date + INTERVAL 1 DAY
  AND ms.status      = 'SCHEDULED'
ORDER BY m.title, l.name, f.name, ms.start_time;

-- ---------------------------------------------------------------------
-- P2 (UI shape): one row per movie + language + format, timings listed
-- in order — matches the theatre page where each movie card shows its
-- time pills. GROUP_CONCAT is presentation only; nothing is stored this way.
-- ---------------------------------------------------------------------
SELECT
    m.title                                   AS movie,
    m.certificate,
    l.name                                    AS language,
    f.name                                    AS format,
    COUNT(*)                                  AS shows,
    GROUP_CONCAT(TIME_FORMAT(ms.start_time, '%h:%i %p')
                 ORDER BY ms.start_time SEPARATOR ', ') AS show_timings
FROM screen sc
JOIN movie_show  ms ON ms.screen_id  = sc.screen_id
JOIN movie       m  ON m.movie_id    = ms.movie_id
JOIN language    l  ON l.language_id = ms.language_id
JOIN format f  ON f.format_id   = ms.format_id
WHERE sc.theatre_id  = @theatre_id
  AND ms.start_time >= @show_date
  AND ms.start_time <  @show_date + INTERVAL 1 DAY
  AND ms.status      = 'SCHEDULED'
GROUP BY m.movie_id, l.language_id, f.format_id
ORDER BY m.title, l.name, f.name;

-- ---------------------------------------------------------------------
-- Supporting query: the 7-date picker (today .. today+6) with the
-- number of shows on each date; a date with 0 shows is greyed out.
-- ---------------------------------------------------------------------
WITH RECURSIVE picker AS (
    SELECT CURDATE() AS show_date
    UNION ALL
    SELECT show_date + INTERVAL 1 DAY FROM picker WHERE show_date < CURDATE() + INTERVAL 6 DAY
)
SELECT
    p.show_date,
    DATE_FORMAT(p.show_date, '%a')    AS day,
    DATE_FORMAT(p.show_date, '%d %b') AS label,
    COUNT(ms.show_id)                 AS shows
FROM picker p
LEFT JOIN movie_show ms
       ON ms.start_time >= p.show_date
      AND ms.start_time <  p.show_date + INTERVAL 1 DAY
      AND ms.status      = 'SCHEDULED'
      AND ms.screen_id IN (SELECT screen_id FROM screen WHERE theatre_id = @theatre_id)
GROUP BY p.show_date
ORDER BY p.show_date;

-- ---------------------------------------------------------------------
-- Plan check: expect access via uk_screen_theatre_name (screen) and a
-- range on uk_show_screen_start (movie_show) — no full scan of shows.
-- ---------------------------------------------------------------------
EXPLAIN
SELECT ms.show_id, ms.start_time
FROM screen sc
JOIN movie_show ms ON ms.screen_id = sc.screen_id
WHERE sc.theatre_id  = @theatre_id
  AND ms.start_time >= @show_date
  AND ms.start_time <  @show_date + INTERVAL 1 DAY
  AND ms.status      = 'SCHEDULED';
