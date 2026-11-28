-- =====================================================================
-- P1 (concurrency): the locking strategy as executable transactions.
-- Run after 01_schema.sql. In the Spring Boot service these are
-- @Transactional repository methods; stored procedures are used here so
-- the strategy can be run and tested directly on MySQL.
--
--   sp_hold_seats             : pessimistic — atomic conditional UPDATE takes
--                               row locks; all-or-nothing hold with a lease
--   sp_handle_payment_webhook : idempotent (event-id dedupe + state guards) and
--                               optimistic (version check) confirmation
--   sp_release_expired_holds  : sweeper; scheduled every minute by an EVENT
-- =====================================================================
USE bookmyshow;

DELIMITER $$

-- ---------------------------------------------------------------------
-- Hold seats for a user. Returns p_result:
--   HELD | ALREADY_PROCESSED (same idempotency key) | SEATS_UNAVAILABLE
--   | INVALID_SELECTION | SHOW_NOT_BOOKABLE
-- ---------------------------------------------------------------------
DROP PROCEDURE IF EXISTS sp_hold_seats $$
CREATE PROCEDURE sp_hold_seats(
    IN  p_user_id         BIGINT UNSIGNED,
    IN  p_show_id         BIGINT UNSIGNED,
    IN  p_seat_ids        JSON,            -- e.g. '[505, 506]'
    IN  p_idempotency_key CHAR(36),
    IN  p_hold_minutes    INT,
    OUT p_booking_id      BIGINT UNSIGNED,
    OUT p_result          VARCHAR(30))
proc: BEGIN
    DECLARE v_requested INT;
    DECLARE v_held      INT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET p_booking_id = NULL;

    -- Retry of a request that already succeeded: return the same booking.
    SELECT booking_id INTO p_booking_id
    FROM booking WHERE idempotency_key = p_idempotency_key;
    IF p_booking_id IS NOT NULL THEN
        SET p_result = 'ALREADY_PROCESSED';
        LEAVE proc;
    END IF;

    SELECT COUNT(DISTINCT j.seat_id) INTO v_requested
    FROM JSON_TABLE(p_seat_ids, '$[*]' COLUMNS (seat_id INT UNSIGNED PATH '$')) j;
    IF v_requested = 0 OR v_requested > 10 OR v_requested <> JSON_LENGTH(p_seat_ids) THEN
        SET p_result = 'INVALID_SELECTION';
        LEAVE proc;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM movie_show
                   WHERE show_id = p_show_id AND status = 'SCHEDULED' AND start_time > NOW()) THEN
        SET p_result = 'SHOW_NOT_BOOKABLE';
        LEAVE proc;
    END IF;

    START TRANSACTION;

    -- The core of double-booking prevention. InnoDB evaluates this WHERE as a
    -- locking read on the latest committed row and X-locks every matching row
    -- until COMMIT. A competing transaction blocks on the same rows, then
    -- re-checks the WHERE after we commit, finds status = 'HELD', and matches
    -- fewer rows. Rows are reached through uk_show_seat in key order, which
    -- keeps lock order consistent across transactions; a rare deadlock is
    -- detected by InnoDB and rolled back (handler below), never a double sale.
    -- An expired HELD seat counts as free, so a lagging sweeper never blocks sales.
    UPDATE show_seat
    SET status          = 'HELD',
        hold_expires_at = NOW() + INTERVAL p_hold_minutes MINUTE,
        version         = version + 1
    WHERE show_id = p_show_id
      AND seat_id IN (SELECT j.seat_id
                      FROM JSON_TABLE(p_seat_ids, '$[*]' COLUMNS (seat_id INT UNSIGNED PATH '$')) j)
      AND (status = 'AVAILABLE' OR (status = 'HELD' AND hold_expires_at < NOW()));

    SET v_held = ROW_COUNT();

    -- All or nothing: if any seat was taken (or does not belong to this show), undo.
    IF v_held <> v_requested THEN
        ROLLBACK;
        SET p_result = 'SEATS_UNAVAILABLE';
        LEAVE proc;
    END IF;

    INSERT INTO booking (user_id, idempotency_key) VALUES (p_user_id, p_idempotency_key);
    SET p_booking_id = LAST_INSERT_ID();

    -- Remember the version we produced, plus the price at this moment.
    INSERT INTO booking_seat (booking_id, show_seat_id, held_version, price)
    SELECT p_booking_id, ss.show_seat_id, ss.version, p.price
    FROM show_seat ss
    JOIN seat s            ON s.seat_id = ss.seat_id
    JOIN show_seat_price p ON p.show_id = ss.show_id AND p.seat_type_id = s.seat_type_id
    WHERE ss.show_id = p_show_id
      AND ss.seat_id IN (SELECT j.seat_id
                         FROM JSON_TABLE(p_seat_ids, '$[*]' COLUMNS (seat_id INT UNSIGNED PATH '$')) j);

    COMMIT;
    SET p_result = 'HELD';
END $$

-- ---------------------------------------------------------------------
-- Process a payment-gateway webhook exactly once. Returns p_result:
--   CONFIRMED | DUPLICATE_IGNORED | REFUND_INITIATED | PAYMENT_FAILED_HOLD_KEPT
--   | NO_OP_ALREADY_FINAL | UNKNOWN_PAYMENT | IGNORED_EVENT_TYPE
-- The HTTP handler returns 200 for every one of these so the gateway stops retrying.
-- ---------------------------------------------------------------------
DROP PROCEDURE IF EXISTS sp_handle_payment_webhook $$
CREATE PROCEDURE sp_handle_payment_webhook(
    IN  p_gateway          VARCHAR(30),
    IN  p_gateway_order_id VARCHAR(64),
    IN  p_gateway_event_id VARCHAR(64),
    IN  p_event_type       VARCHAR(50),
    OUT p_result           VARCHAR(30))
proc: BEGIN
    DECLARE v_payment_id     BIGINT UNSIGNED;
    DECLARE v_booking_id     BIGINT UNSIGNED;
    DECLARE v_payment_status VARCHAR(20);
    DECLARE v_booking_status VARCHAR(20);
    DECLARE v_seats          INT DEFAULT 0;
    DECLARE v_still_ours     INT DEFAULT 0;
    DECLARE v_duplicate      TINYINT DEFAULT 0;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    -- 1. Lock the payment row: concurrent deliveries for the same payment queue up here.
    SELECT payment_id, booking_id, status
      INTO v_payment_id, v_booking_id, v_payment_status
    FROM payment
    WHERE gateway = p_gateway AND gateway_order_id = p_gateway_order_id
    FOR UPDATE;

    IF v_payment_id IS NULL THEN
        ROLLBACK;
        SET p_result = 'UNKNOWN_PAYMENT';
        LEAVE proc;
    END IF;

    -- 2. Dedupe on the gateway's event id (primary key). Same transaction as the
    --    state change, so "recorded" and "applied" can never diverge.
    BEGIN
        DECLARE CONTINUE HANDLER FOR 1062 SET v_duplicate = 1;
        INSERT INTO payment_webhook_event (gateway_event_id, payment_id, event_type)
        VALUES (p_gateway_event_id, v_payment_id, p_event_type);
    END;

    IF v_duplicate = 1 THEN
        COMMIT;
        SET p_result = 'DUPLICATE_IGNORED';
        LEAVE proc;
    END IF;

    SELECT status INTO v_booking_status FROM booking WHERE booking_id = v_booking_id FOR UPDATE;

    IF p_event_type = 'payment.captured' THEN
        -- 3. State guard: a different event id for an already-final payment is a no-op.
        IF v_payment_status <> 'CREATED' THEN
            COMMIT;
            SET p_result = 'NO_OP_ALREADY_FINAL';
            LEAVE proc;
        END IF;

        UPDATE payment SET status = 'CAPTURED' WHERE payment_id = v_payment_id;

        -- 4. Optimistic check: lock this booking's seats and verify each still
        --    carries the version our hold produced. Any other change (sweeper
        --    release, or someone re-holding an expired seat) bumped the version.
        SELECT COUNT(*), COALESCE(SUM(ss.status = 'HELD' AND ss.version = bs.held_version), 0)
          INTO v_seats, v_still_ours
        FROM booking_seat bs
        JOIN show_seat ss ON ss.show_seat_id = bs.show_seat_id
        WHERE bs.booking_id = v_booking_id
        FOR UPDATE;

        IF v_booking_status = 'PENDING' AND v_seats > 0 AND v_seats = v_still_ours THEN
            UPDATE show_seat ss
            JOIN booking_seat bs ON bs.show_seat_id = ss.show_seat_id
            SET ss.status = 'BOOKED', ss.hold_expires_at = NULL, ss.version = ss.version + 1
            WHERE bs.booking_id = v_booking_id;

            UPDATE booking SET status = 'CONFIRMED', confirmed_at = NOW()
            WHERE booking_id = v_booking_id;

            SET p_result = 'CONFIRMED';
        ELSE
            -- Money captured but the hold was lost: refund, release whatever is still ours.
            UPDATE payment SET status = 'REFUND_INITIATED' WHERE payment_id = v_payment_id;
            UPDATE booking SET status = 'FAILED'
            WHERE booking_id = v_booking_id AND status = 'PENDING';
            UPDATE show_seat ss
            JOIN booking_seat bs ON bs.show_seat_id = ss.show_seat_id
            SET ss.status = 'AVAILABLE', ss.hold_expires_at = NULL, ss.version = ss.version + 1
            WHERE bs.booking_id = v_booking_id
              AND ss.status = 'HELD' AND ss.version = bs.held_version;

            SET p_result = 'REFUND_INITIATED';
        END IF;

    ELSEIF p_event_type = 'payment.failed' THEN
        -- Seats stay held so the user can retry payment until the lease ends.
        UPDATE payment SET status = 'FAILED'
        WHERE payment_id = v_payment_id AND status = 'CREATED';
        SET p_result = 'PAYMENT_FAILED_HOLD_KEPT';

    ELSE
        SET p_result = 'IGNORED_EVENT_TYPE';
    END IF;

    COMMIT;
END $$

-- ---------------------------------------------------------------------
-- Sweeper: release expired holds, then expire bookings that lost a seat.
-- ---------------------------------------------------------------------
DROP PROCEDURE IF EXISTS sp_release_expired_holds $$
CREATE PROCEDURE sp_release_expired_holds(
    OUT p_released_seats   INT,
    OUT p_expired_bookings INT)
BEGIN
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    -- Uses idx_show_seat_expiry (status, hold_expires_at). The version bump
    -- invalidates the old hold, so a late payment for it gets refunded.
    UPDATE show_seat
    SET status = 'AVAILABLE', hold_expires_at = NULL, version = version + 1
    WHERE status = 'HELD' AND hold_expires_at < NOW();
    SET p_released_seats = ROW_COUNT();

    -- A PENDING booking is dead once any of its seats moved past its hold version
    -- (released here, or re-held by someone else after the lease ran out).
    UPDATE booking b
    SET b.status = 'EXPIRED'
    WHERE b.status = 'PENDING'
      AND EXISTS (SELECT 1
                  FROM booking_seat bs
                  JOIN show_seat ss ON ss.show_seat_id = bs.show_seat_id
                  WHERE bs.booking_id = b.booking_id
                    AND ss.version <> bs.held_version);
    SET p_expired_bookings = ROW_COUNT();

    COMMIT;
END $$

DELIMITER ;

-- Timer: run the sweeper every minute (event_scheduler is ON by default in MySQL 8).
DROP EVENT IF EXISTS ev_release_expired_holds;
CREATE EVENT ev_release_expired_holds
    ON SCHEDULE EVERY 1 MINUTE
    DO CALL sp_release_expired_holds(@released_seats, @expired_bookings);
