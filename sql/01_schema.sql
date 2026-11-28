-- =====================================================================
-- BookMyShow-style ticketing backend — P1: schema (MySQL 8.0.16+)
-- Normalized to BCNF. Seat inventory is one row per (show, seat), which
-- is the single unit of locking: a seat can never be double-booked
-- because its state lives in exactly one row.
-- =====================================================================

DROP DATABASE IF EXISTS bookmyshow;
CREATE DATABASE bookmyshow CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE bookmyshow;

-- ---------------------------------------------------------------------
-- Location & venue
-- ---------------------------------------------------------------------
CREATE TABLE city (
    city_id     INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    name        VARCHAR(100)  NOT NULL,
    state       VARCHAR(100)  NOT NULL,
    PRIMARY KEY (city_id),
    UNIQUE KEY uk_city_name_state (name, state)
) ENGINE = InnoDB;

CREATE TABLE theatre (
    theatre_id  INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    city_id     INT UNSIGNED  NOT NULL,
    name        VARCHAR(150)  NOT NULL,
    address     VARCHAR(255)  NOT NULL,
    PRIMARY KEY (theatre_id),
    UNIQUE KEY uk_theatre_city_name (city_id, name),
    CONSTRAINT fk_theatre_city FOREIGN KEY (city_id) REFERENCES city (city_id)
) ENGINE = InnoDB;

CREATE TABLE screen (
    screen_id   INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    theatre_id  INT UNSIGNED  NOT NULL,
    name        VARCHAR(50)   NOT NULL,              -- "Audi 1", "Screen 2"
    PRIMARY KEY (screen_id),
    UNIQUE KEY uk_screen_theatre_name (theatre_id, name),   -- also serves theatre_id lookups (P2)
    CONSTRAINT fk_screen_theatre FOREIGN KEY (theatre_id) REFERENCES theatre (theatre_id)
) ENGINE = InnoDB;

CREATE TABLE seat_type (
    seat_type_id SMALLINT UNSIGNED NOT NULL AUTO_INCREMENT,
    name        VARCHAR(30)   NOT NULL,              -- REGULAR / PREMIUM / RECLINER
    PRIMARY KEY (seat_type_id),
    UNIQUE KEY uk_seat_type_name (name)
) ENGINE = InnoDB;

-- Physical seat layout of a screen. Seat type is per seat (not per row):
-- real layouts mix seat types within a row (side seats, wheelchair bays).
CREATE TABLE seat (
    seat_id     INT UNSIGNED      NOT NULL AUTO_INCREMENT,
    screen_id   INT UNSIGNED      NOT NULL,
    row_label   VARCHAR(3)        NOT NULL,
    seat_number SMALLINT UNSIGNED NOT NULL,
    seat_type_id SMALLINT UNSIGNED NOT NULL,
    PRIMARY KEY (seat_id),
    UNIQUE KEY uk_seat_position (screen_id, row_label, seat_number),
    CONSTRAINT fk_seat_screen   FOREIGN KEY (screen_id)   REFERENCES screen (screen_id),
    CONSTRAINT fk_seat_type FOREIGN KEY (seat_type_id) REFERENCES seat_type (seat_type_id)
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- Catalogue (multi-valued languages split out for 1NF)
-- ---------------------------------------------------------------------
CREATE TABLE movie (
    movie_id     INT UNSIGNED      NOT NULL AUTO_INCREMENT,
    title        VARCHAR(200)      NOT NULL,
    duration_min SMALLINT UNSIGNED NOT NULL,
    certificate  ENUM('U','UA7+','UA13+','UA16+','A','S') NOT NULL,
    release_date DATE              NOT NULL,
    PRIMARY KEY (movie_id),
    CONSTRAINT chk_movie_duration CHECK (duration_min > 0)
) ENGINE = InnoDB;

CREATE TABLE language (
    language_id SMALLINT UNSIGNED NOT NULL AUTO_INCREMENT,
    name        VARCHAR(50)       NOT NULL,
    PRIMARY KEY (language_id),
    UNIQUE KEY uk_language_name (name)
) ENGINE = InnoDB;

-- Languages a movie is released in; a show may only use one of these.
CREATE TABLE movie_language (
    movie_id    INT UNSIGNED      NOT NULL,
    language_id SMALLINT UNSIGNED NOT NULL,
    PRIMARY KEY (movie_id, language_id),
    CONSTRAINT fk_ml_movie    FOREIGN KEY (movie_id)    REFERENCES movie (movie_id),
    CONSTRAINT fk_ml_language FOREIGN KEY (language_id) REFERENCES language (language_id)
) ENGINE = InnoDB;

CREATE TABLE format (
    format_id   SMALLINT UNSIGNED NOT NULL AUTO_INCREMENT,
    name        VARCHAR(30)       NOT NULL,          -- 2D / 3D / IMAX 2D / 4DX
    PRIMARY KEY (format_id),
    UNIQUE KEY uk_format_name (name)
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- Shows & pricing
-- ---------------------------------------------------------------------
-- "show" is a reserved word in MySQL, hence movie_show.
-- theatre and show date are NOT stored: theatre comes from screen, the
-- date from start_time (storing either would be a transitive/derived
-- dependency). Times are theatre-local (IST) — single-timezone market.
CREATE TABLE movie_show (
    show_id     BIGINT UNSIGNED   NOT NULL AUTO_INCREMENT,
    screen_id   INT UNSIGNED      NOT NULL,
    movie_id    INT UNSIGNED      NOT NULL,
    language_id SMALLINT UNSIGNED NOT NULL,
    format_id   SMALLINT UNSIGNED NOT NULL,
    start_time  DATETIME          NOT NULL,
    end_time    DATETIME          NOT NULL,          -- scheduled slot incl. ads/interval/cleaning
    status      ENUM('SCHEDULED','CANCELLED') NOT NULL DEFAULT 'SCHEDULED',
    PRIMARY KEY (show_id),
    -- One show per screen per start time; also THE index for P2:
    -- screen_id equality + start_time range scan.
    UNIQUE KEY uk_show_screen_start (screen_id, start_time),
    KEY idx_show_movie_start (movie_id, start_time),        -- "where is movie X playing"
    CONSTRAINT fk_show_screen         FOREIGN KEY (screen_id) REFERENCES screen (screen_id),
    CONSTRAINT fk_show_movie_language FOREIGN KEY (movie_id, language_id)
        REFERENCES movie_language (movie_id, language_id),
    CONSTRAINT fk_format         FOREIGN KEY (format_id) REFERENCES format (format_id),
    CONSTRAINT chk_show_times CHECK (end_time > start_time)
) ENGINE = InnoDB;

-- Price is decided per show per seat seat type (weekend/evening/IMAX pricing).
CREATE TABLE show_seat_price (
    show_id     BIGINT UNSIGNED   NOT NULL,
    seat_type_id SMALLINT UNSIGNED NOT NULL,
    price       DECIMAL(8,2)      NOT NULL,
    PRIMARY KEY (show_id, seat_type_id),
    CONSTRAINT fk_ssp_show     FOREIGN KEY (show_id)     REFERENCES movie_show (show_id),
    CONSTRAINT fk_ssp_seat_type FOREIGN KEY (seat_type_id) REFERENCES seat_type (seat_type_id),
    CONSTRAINT chk_ssp_price CHECK (price > 0)
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- Seat inventory — the locking unit
-- ---------------------------------------------------------------------
-- One row per (show, seat), created when the show is scheduled.
--   status          : AVAILABLE -> HELD -> BOOKED (or back to AVAILABLE)
--   hold_expires_at : lease end for a HELD seat. A HELD seat whose lease
--                     has passed is treated as free even before the
--                     sweeper runs, so a crashed/slow sweeper can never
--                     leave seats stuck.
--   version         : bumped on EVERY state change. Bookings remember the
--                     version they got at hold time, so a stale hold
--                     (expired and re-taken by someone else) can never be
--                     confirmed — optimistic check at payment time.
CREATE TABLE show_seat (
    show_seat_id    BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    show_id         BIGINT UNSIGNED NOT NULL,
    seat_id         INT UNSIGNED    NOT NULL,
    status          ENUM('AVAILABLE','HELD','BOOKED') NOT NULL DEFAULT 'AVAILABLE',
    hold_expires_at DATETIME        NULL,
    version         INT UNSIGNED    NOT NULL DEFAULT 0,
    PRIMARY KEY (show_seat_id),
    UNIQUE KEY uk_show_seat (show_id, seat_id),             -- seat map + hold lookups
    KEY idx_show_seat_expiry (status, hold_expires_at),     -- sweeper
    CONSTRAINT fk_ss_show FOREIGN KEY (show_id) REFERENCES movie_show (show_id),
    CONSTRAINT fk_ss_seat FOREIGN KEY (seat_id) REFERENCES seat (seat_id),
    CONSTRAINT chk_ss_hold CHECK ((status = 'HELD') = (hold_expires_at IS NOT NULL))
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- Users, bookings, payments
-- ---------------------------------------------------------------------
CREATE TABLE app_user (
    user_id     BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    full_name   VARCHAR(120)    NOT NULL,
    email       VARCHAR(190)    NOT NULL,
    phone       VARCHAR(15)     NOT NULL,
    created_at  DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (user_id),
    UNIQUE KEY uk_user_email (email),
    UNIQUE KEY uk_user_phone (phone)
) ENGINE = InnoDB;

-- The show and total amount are NOT stored on booking: the show is reached
-- through booking_seat -> show_seat, and the total is SUM(booking_seat.price).
-- idempotency_key (client-generated UUID) makes "create booking" retry-safe.
CREATE TABLE booking (
    booking_id      BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    user_id         BIGINT UNSIGNED NOT NULL,
    idempotency_key CHAR(36)        NOT NULL,
    status          ENUM('PENDING','CONFIRMED','EXPIRED','CANCELLED','FAILED') NOT NULL DEFAULT 'PENDING',
    created_at      DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,
    confirmed_at    DATETIME        NULL,
    PRIMARY KEY (booking_id),
    UNIQUE KEY uk_booking_idempotency (idempotency_key),
    KEY idx_booking_user (user_id, created_at),
    KEY idx_booking_status (status, created_at),
    CONSTRAINT fk_booking_user FOREIGN KEY (user_id) REFERENCES app_user (user_id)
) ENGINE = InnoDB;

-- Seats in a booking.
--   held_version : show_seat.version right after this booking's hold.
--   price        : price charged at booking time (snapshot; show prices may change later).
CREATE TABLE booking_seat (
    booking_id   BIGINT UNSIGNED NOT NULL,
    show_seat_id BIGINT UNSIGNED NOT NULL,
    held_version INT UNSIGNED    NOT NULL,
    price        DECIMAL(8,2)    NOT NULL,
    PRIMARY KEY (booking_id, show_seat_id),
    KEY idx_bs_show_seat (show_seat_id),
    CONSTRAINT fk_bs_booking   FOREIGN KEY (booking_id)   REFERENCES booking (booking_id),
    CONSTRAINT fk_bs_show_seat FOREIGN KEY (show_seat_id) REFERENCES show_seat (show_seat_id),
    CONSTRAINT chk_bs_price CHECK (price > 0)
) ENGINE = InnoDB;

-- One booking can have several payment attempts.
CREATE TABLE payment (
    payment_id       BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    booking_id       BIGINT UNSIGNED NOT NULL,
    gateway          VARCHAR(30)     NOT NULL,
    gateway_order_id VARCHAR(64)     NOT NULL,
    amount           DECIMAL(10,2)   NOT NULL,
    currency         CHAR(3)         NOT NULL DEFAULT 'INR',
    status           ENUM('CREATED','CAPTURED','FAILED','REFUND_INITIATED','REFUNDED') NOT NULL DEFAULT 'CREATED',
    created_at       DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at       DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (payment_id),
    UNIQUE KEY uk_payment_gateway_order (gateway, gateway_order_id),
    KEY idx_payment_booking (booking_id),
    CONSTRAINT fk_payment_booking FOREIGN KEY (booking_id) REFERENCES booking (booking_id),
    CONSTRAINT chk_payment_amount CHECK (amount > 0)
) ENGINE = InnoDB;

-- Webhook de-duplication: the gateway's event id is the primary key, so a
-- redelivered event fails the insert and is acknowledged without re-processing.
CREATE TABLE payment_webhook_event (
    gateway_event_id VARCHAR(64)     NOT NULL,
    payment_id       BIGINT UNSIGNED NOT NULL,
    event_type       VARCHAR(50)     NOT NULL,       -- payment.captured / payment.failed
    received_at      DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (gateway_event_id),
    KEY idx_pwe_payment (payment_id),
    CONSTRAINT fk_pwe_payment FOREIGN KEY (payment_id) REFERENCES payment (payment_id)
) ENGINE = InnoDB;
