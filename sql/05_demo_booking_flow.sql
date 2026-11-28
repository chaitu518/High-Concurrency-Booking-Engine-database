-- =====================================================================
-- Walkthrough of the locking strategy on tomorrow's 20:15 IMAX show
-- (AMB Cinemas, Audi 1). Run after 01–04. Each step prints its result.
-- =====================================================================
USE bookmyshow;

SET @show := (SELECT show_id FROM movie_show
              WHERE screen_id = 1 AND start_time = TIMESTAMP(CURDATE() + INTERVAL 1 DAY, '20:15'));
SET @a1_a2 := (SELECT JSON_ARRAYAGG(seat_id) FROM seat WHERE screen_id = 1 AND row_label = 'A' AND seat_number IN (1, 2));
SET @a2_a3 := (SELECT JSON_ARRAYAGG(seat_id) FROM seat WHERE screen_id = 1 AND row_label = 'A' AND seat_number IN (2, 3));
SET @a5    := (SELECT JSON_ARRAYAGG(seat_id) FROM seat WHERE screen_id = 1 AND row_label = 'A' AND seat_number = 5);

-- 1. Ravi holds A1+A2 for 10 minutes.
SET @key1 := UUID();
CALL sp_hold_seats(1, @show, @a1_a2, @key1, 10, @b1, @r);
SELECT '1. hold A1,A2' AS step, @r AS result, @b1 AS booking_id;

-- 2. Client retries the same request (same idempotency key): same booking back, nothing new held.
CALL sp_hold_seats(1, @show, @a1_a2, @key1, 10, @b, @r);
SELECT '2. retry same key' AS step, @r AS result, @b AS booking_id;

-- 3. Ananya tries A2+A3 — A2 is taken, so nothing is held (A3 stays AVAILABLE).
CALL sp_hold_seats(2, @show, @a2_a3, UUID(), 10, @b, @r);
SELECT '3. hold A2,A3' AS step, @r AS result,
       (SELECT ss.status FROM show_seat ss JOIN seat s USING (seat_id)
        WHERE ss.show_id = @show AND s.row_label = 'A' AND s.seat_number = 3) AS a3_status;

-- 4. Payment order created for booking 1; gateway sends payment.captured.
INSERT INTO payment (booking_id, gateway, gateway_order_id, amount)
SELECT @b1, 'RAZORPAY', 'order_DEMO_0001', SUM(price) FROM booking_seat WHERE booking_id = @b1;
CALL sp_handle_payment_webhook('RAZORPAY', 'order_DEMO_0001', 'evt_DEMO_0001', 'payment.captured', @r);
SELECT '4. webhook captured' AS step, @r AS result;

-- 5. Gateway redelivers the same event: acknowledged, not re-applied.
CALL sp_handle_payment_webhook('RAZORPAY', 'order_DEMO_0001', 'evt_DEMO_0001', 'payment.captured', @r);
SELECT '5. same webhook again' AS step, @r AS result;

-- 6. Stale hold: Ananya holds A5 with a 0-minute lease, lets it lapse, Karthik
--    takes A5, then Ananya's payment lands. The version check refuses to
--    confirm a hold she no longer owns, so her money is refunded.
CALL sp_hold_seats(2, @show, @a5, UUID(), 0, @b2, @r);
DO SLEEP(1.1);
CALL sp_hold_seats(3, @show, @a5, UUID(), 10, @b3, @r);
SELECT '6a. Karthik takes lapsed A5' AS step, @r AS result;
INSERT INTO payment (booking_id, gateway, gateway_order_id, amount)
SELECT @b2, 'RAZORPAY', 'order_DEMO_0002', SUM(price) FROM booking_seat WHERE booking_id = @b2;
CALL sp_handle_payment_webhook('RAZORPAY', 'order_DEMO_0002', 'evt_DEMO_0002', 'payment.captured', @r);
SELECT '6b. late webhook for lapsed hold' AS step, @r AS result;

-- 7. Final state of row A on this show.
SELECT CONCAT(s.row_label, s.seat_number) AS seat, ss.status, ss.version, ss.hold_expires_at
FROM show_seat ss JOIN seat s USING (seat_id)
WHERE ss.show_id = @show AND s.row_label = 'A'
ORDER BY s.seat_number;

SELECT b.booking_id, u.full_name, b.status, p.status AS payment_status
FROM booking b
JOIN app_user u USING (user_id)
LEFT JOIN payment p ON p.booking_id = b.booking_id
WHERE b.booking_id IN (@b1, @b2, @b3)
ORDER BY b.booking_id;
