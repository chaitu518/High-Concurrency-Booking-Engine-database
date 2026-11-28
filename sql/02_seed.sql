-- =====================================================================
-- P1: sample data. Run after 01_schema.sql.
-- Show dates are relative to CURDATE() (today .. today+6), so the
-- 7-date picker and the P2 query always have data whenever this runs.
-- =====================================================================
USE bookmyshow;

INSERT INTO city (city_id, name, state) VALUES
    (1, 'Hyderabad', 'Telangana'),
    (2, 'Bengaluru', 'Karnataka');

INSERT INTO theatre (theatre_id, city_id, name, address) VALUES
    (1, 1, 'AMB Cinemas: Gachibowli', 'Sarath City Capital Mall, Kondapur, Hyderabad'),
    (2, 1, 'PVR Nexus: Kukatpally',   'Nexus Hyderabad Mall, KPHB, Hyderabad'),
    (3, 2, 'INOX Garuda Mall',        'Garuda Mall, Magrath Road, Bengaluru');

INSERT INTO screen (screen_id, theatre_id, name) VALUES
    (1, 1, 'Audi 1'), (2, 1, 'Audi 2'), (3, 1, 'Audi 3'),
    (4, 2, 'Screen 1'), (5, 2, 'Screen 2'),
    (6, 3, 'Screen 1');

INSERT INTO seat_type (seat_type_id, name) VALUES
    (1, 'REGULAR'), (2, 'PREMIUM'), (3, 'RECLINER');

-- Every screen: rows A–D x seats 1–6 (24 seats).
-- A, B = REGULAR; C = PREMIUM except side seats C1/C6 (REGULAR); D = RECLINER.
INSERT INTO seat (screen_id, row_label, seat_number, seat_type_id)
WITH RECURSIVE n AS (SELECT 1 AS num UNION ALL SELECT num + 1 FROM n WHERE num < 6),
r AS (SELECT 'A' AS row_label UNION ALL SELECT 'B' UNION ALL SELECT 'C' UNION ALL SELECT 'D')
SELECT s.screen_id, r.row_label, n.num,
       CASE
           WHEN r.row_label IN ('A','B')                    THEN 1
           WHEN r.row_label = 'C' AND n.num IN (1, 6)       THEN 1
           WHEN r.row_label = 'C'                           THEN 2
           ELSE 3
       END
FROM screen s CROSS JOIN r CROSS JOIN n
ORDER BY s.screen_id, r.row_label, n.num;

INSERT INTO language (language_id, name) VALUES
    (1, 'Telugu'), (2, 'Hindi'), (3, 'English'), (4, 'Tamil');

INSERT INTO format (format_id, name) VALUES
    (1, '2D'), (2, '3D'), (3, 'IMAX 2D'), (4, '4DX');

-- Fictional titles.
INSERT INTO movie (movie_id, title, duration_min, certificate, release_date) VALUES
    (1, 'Agni Rekha',      165, 'UA13+', '2026-11-20'),
    (2, 'The Quiet Orbit', 148, 'UA7+',  '2026-11-13'),
    (3, 'Biryani Wars',    132, 'U',     '2026-11-27'),
    (4, 'Red Corridor',    141, 'A',     '2026-11-06');

INSERT INTO movie_language (movie_id, language_id) VALUES
    (1, 1), (1, 2), (1, 4),     -- Agni Rekha: Telugu, Hindi, Tamil
    (2, 3), (2, 2),             -- The Quiet Orbit: English, Hindi
    (3, 1),                     -- Biryani Wars: Telugu
    (4, 2), (4, 1);             -- Red Corridor: Hindi, Telugu

-- ---------------------------------------------------------------------
-- Shows: a daily schedule template repeated for the next 7 days.
-- end_time = start + runtime + 20 min (ads, interval, cleaning).
-- ---------------------------------------------------------------------
INSERT INTO movie_show (screen_id, movie_id, language_id, format_id, start_time, end_time)
WITH RECURSIVE d AS (SELECT 0 AS day_offset UNION ALL SELECT day_offset + 1 FROM d WHERE day_offset < 6),
tpl (screen_id, movie_id, language_id, format_id, start_hhmm) AS (
              SELECT 1, 1, 1, 3, '09:00'   -- AMB Audi 1: Agni Rekha, Telugu, IMAX
    UNION ALL SELECT 1, 1, 1, 3, '12:45'
    UNION ALL SELECT 1, 1, 1, 3, '16:30'
    UNION ALL SELECT 1, 1, 1, 3, '20:15'
    UNION ALL SELECT 2, 2, 3, 1, '10:00'   -- AMB Audi 2: The Quiet Orbit, English / Hindi 3D, then Red Corridor
    UNION ALL SELECT 2, 2, 3, 1, '13:15'
    UNION ALL SELECT 2, 2, 2, 2, '16:30'
    UNION ALL SELECT 2, 4, 2, 1, '19:45'
    UNION ALL SELECT 3, 3, 1, 1, '11:00'   -- AMB Audi 3: Biryani Wars, Agni Rekha (Hindi), Red Corridor (Telugu)
    UNION ALL SELECT 3, 3, 1, 1, '14:00'
    UNION ALL SELECT 3, 1, 2, 1, '17:00'
    UNION ALL SELECT 3, 4, 1, 1, '21:00'
    UNION ALL SELECT 4, 1, 1, 1, '10:30'   -- PVR Screen 1: Agni Rekha, Telugu
    UNION ALL SELECT 4, 1, 1, 1, '14:15'
    UNION ALL SELECT 4, 1, 1, 1, '18:00'
    UNION ALL SELECT 4, 1, 1, 1, '21:45'
    UNION ALL SELECT 5, 2, 3, 2, '11:15'   -- PVR Screen 2: The Quiet Orbit 3D, Biryani Wars
    UNION ALL SELECT 5, 2, 3, 2, '15:00'
    UNION ALL SELECT 5, 3, 1, 1, '18:30'
    UNION ALL SELECT 5, 3, 1, 1, '21:30'
    UNION ALL SELECT 6, 1, 4, 1, '10:00'   -- INOX Bengaluru: Agni Rekha, Tamil
    UNION ALL SELECT 6, 1, 4, 1, '14:00'
    UNION ALL SELECT 6, 1, 4, 1, '18:00'
)
SELECT t.screen_id, t.movie_id, t.language_id, t.format_id,
       TIMESTAMP(CURDATE() + INTERVAL d.day_offset DAY, t.start_hhmm),
       TIMESTAMP(CURDATE() + INTERVAL d.day_offset DAY, t.start_hhmm) + INTERVAL (m.duration_min + 20) MINUTE
FROM d
CROSS JOIN tpl t
JOIN movie m ON m.movie_id = t.movie_id
ORDER BY d.day_offset, t.screen_id, t.start_hhmm;

-- One cancelled show (tomorrow, AMB Audi 3, 21:00) to show the status filter in P2.
UPDATE movie_show
SET status = 'CANCELLED'
WHERE screen_id = 3
  AND start_time = TIMESTAMP(CURDATE() + INTERVAL 1 DAY, '21:00');

-- Pricing: base by seat type, +100 for IMAX, +50 for shows from 18:00.
INSERT INTO show_seat_price (show_id, seat_type_id, price)
SELECT ms.show_id, sc.seat_type_id,
       CASE sc.name WHEN 'REGULAR' THEN 200 WHEN 'PREMIUM' THEN 300 ELSE 500 END
     + CASE WHEN ms.format_id = 3 THEN 100 ELSE 0 END
     + CASE WHEN TIME(ms.start_time) >= '18:00' THEN 50 ELSE 0 END
FROM movie_show ms CROSS JOIN seat_type sc;

-- Seat inventory: one AVAILABLE row per seat of the show's screen.
INSERT INTO show_seat (show_id, seat_id)
SELECT ms.show_id, s.seat_id
FROM movie_show ms
JOIN seat s ON s.screen_id = ms.screen_id
ORDER BY ms.show_id, s.seat_id;

-- ---------------------------------------------------------------------
-- Users and three sample bookings on tomorrow's 20:15 IMAX show (AMB Audi 1)
-- ---------------------------------------------------------------------
INSERT INTO app_user (user_id, full_name, email, phone) VALUES
    (1, 'Ravi Teja',     'ravi.teja@example.com',     '+919800000001'),
    (2, 'Ananya Reddy',  'ananya.reddy@example.com',  '+919800000002'),
    (3, 'Karthik Iyer',  'karthik.iyer@example.com',  '+919800000003');

SET @demo_show := (SELECT show_id FROM movie_show
                   WHERE screen_id = 1
                     AND start_time = TIMESTAMP(CURDATE() + INTERVAL 1 DAY, '20:15'));

-- Booking 1 — CONFIRMED: D3, D4 (recliners). Seats went HELD (v1) -> BOOKED (v2).
INSERT INTO booking (booking_id, user_id, idempotency_key, status, created_at, confirmed_at) VALUES
    (1, 1, '6f1c2a3e-0001-4a1b-9c1d-000000000001', 'CONFIRMED', NOW() - INTERVAL 30 MINUTE, NOW() - INTERVAL 27 MINUTE);

UPDATE show_seat ss JOIN seat s ON s.seat_id = ss.seat_id
SET ss.status = 'BOOKED', ss.version = 2
WHERE ss.show_id = @demo_show AND s.row_label = 'D' AND s.seat_number IN (3, 4);

INSERT INTO booking_seat (booking_id, show_seat_id, held_version, price)
SELECT 1, ss.show_seat_id, 1, p.price
FROM show_seat ss
JOIN seat s             ON s.seat_id = ss.seat_id
JOIN show_seat_price p  ON p.show_id = ss.show_id AND p.seat_type_id = s.seat_type_id
WHERE ss.show_id = @demo_show AND s.row_label = 'D' AND s.seat_number IN (3, 4);

INSERT INTO payment (payment_id, booking_id, gateway, gateway_order_id, amount, status) VALUES
    (1, 1, 'RAZORPAY', 'order_Q1A2B3C4D5', 1300.00, 'CAPTURED');

INSERT INTO payment_webhook_event (gateway_event_id, payment_id, event_type, received_at) VALUES
    ('evt_Q1A2B3C4D5_captured', 1, 'payment.captured', NOW() - INTERVAL 27 MINUTE);

-- Booking 2 — PENDING: C3, C4 held for 10 minutes (v1), payment created, awaiting webhook.
INSERT INTO booking (booking_id, user_id, idempotency_key, status) VALUES
    (2, 2, '6f1c2a3e-0002-4a1b-9c1d-000000000002', 'PENDING');

UPDATE show_seat ss JOIN seat s ON s.seat_id = ss.seat_id
SET ss.status = 'HELD', ss.hold_expires_at = NOW() + INTERVAL 10 MINUTE, ss.version = 1
WHERE ss.show_id = @demo_show AND s.row_label = 'C' AND s.seat_number IN (3, 4);

INSERT INTO booking_seat (booking_id, show_seat_id, held_version, price)
SELECT 2, ss.show_seat_id, 1, p.price
FROM show_seat ss
JOIN seat s             ON s.seat_id = ss.seat_id
JOIN show_seat_price p  ON p.show_id = ss.show_id AND p.seat_type_id = s.seat_type_id
WHERE ss.show_id = @demo_show AND s.row_label = 'C' AND s.seat_number IN (3, 4);

INSERT INTO payment (payment_id, booking_id, gateway, gateway_order_id, amount, status) VALUES
    (2, 2, 'RAZORPAY', 'order_Q9Z8Y7X6W5', 900.00, 'CREATED');

-- Booking 3 — EXPIRED: B1 was held (v1), never paid, released by the sweeper (v2).
INSERT INTO booking (booking_id, user_id, idempotency_key, status, created_at) VALUES
    (3, 3, '6f1c2a3e-0003-4a1b-9c1d-000000000003', 'EXPIRED', NOW() - INTERVAL 45 MINUTE);

UPDATE show_seat ss JOIN seat s ON s.seat_id = ss.seat_id
SET ss.version = 2
WHERE ss.show_id = @demo_show AND s.row_label = 'B' AND s.seat_number = 1;

INSERT INTO booking_seat (booking_id, show_seat_id, held_version, price)
SELECT 3, ss.show_seat_id, 1, p.price
FROM show_seat ss
JOIN seat s             ON s.seat_id = ss.seat_id
JOIN show_seat_price p  ON p.show_id = ss.show_id AND p.seat_type_id = s.seat_type_id
WHERE ss.show_id = @demo_show AND s.row_label = 'B' AND s.seat_number = 1;
