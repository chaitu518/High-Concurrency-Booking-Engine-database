#!/usr/bin/env bash
# Concurrency proof for the seat-locking strategy.
# Rebuilds the database, then fires parallel MySQL clients at the procedures.
#
# Usage:  ./scripts/concurrency_test.sh
#         MYSQL="mysql -h127.0.0.1 -uroot -psecret" ./scripts/concurrency_test.sh
set -euo pipefail

MYSQL=${MYSQL:-"mysql -uroot"}
PARALLEL=${PARALLEL:-100}
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FAILED=0

q() { $MYSQL -N -B bookmyshow -e "$1"; }
check() {  # check <name> <expected> <actual>
  if [[ "$2" == "$3" ]]; then echo "  PASS  $1 (= $3)"; else echo "  FAIL  $1: expected $2, got $3"; FAILED=1; fi
}

echo "Rebuilding database..."
for f in 01_schema.sql 02_seed.sql 04_locking_procedures.sql; do $MYSQL < "$ROOT/sql/$f"; done

# Tomorrow's 18:00 show on PVR Screen 1 (screen 4): untouched by the seed bookings.
SHOW=$(q "SELECT show_id FROM movie_show WHERE screen_id = 4 AND start_time = TIMESTAMP(CURDATE() + INTERVAL 1 DAY, '18:00')")
seat() { q "SELECT seat_id FROM seat WHERE screen_id = 4 AND row_label = '$1' AND seat_number = $2"; }

# ---------------------------------------------------------------------
echo
echo "Test 1: 300 users race for the same two seats (B3, B4), $PARALLEL at a time"
PAIR="[$(seat B 3), $(seat B 4)]"
seq 1 300 | xargs -P "$PARALLEL" -I{} \
  $MYSQL -N -B bookmyshow -e "CALL sp_hold_seats(1 + {} % 3, $SHOW, '$PAIR', UUID(), 10, @b, @r); SELECT @r;" \
  > /tmp/t1.out || true
check "winners"                     1   "$(grep -c '^HELD$' /tmp/t1.out || true)"
check "rejected (SEATS_UNAVAILABLE)" 299 "$(grep -c '^SEATS_UNAVAILABLE$' /tmp/t1.out || true)"
check "seats held on the show"       2   "$(q "SELECT COUNT(*) FROM show_seat WHERE show_id = $SHOW AND status = 'HELD'")"
check "bookings created"             1   "$(q "SELECT COUNT(DISTINCT booking_id) FROM booking_seat bs JOIN show_seat ss USING (show_seat_id) WHERE ss.show_id = $SHOW")"

# ---------------------------------------------------------------------
echo
echo "Test 2: 400 users ask for random overlapping pairs in rows A, C, D (deadlock + all-or-nothing check)"
ROWS_JSON=$(q "SELECT JSON_ARRAYAGG(seat_id) FROM seat WHERE screen_id = 4 AND row_label IN ('A','C','D')")
seq 1 400 | xargs -P "$PARALLEL" -I{} bash -c '
  ids=($(echo '"'$ROWS_JSON'"' | tr -d "[] " | tr "," " "))
  i=$((RANDOM % (${#ids[@]} - 1)))
  if (( RANDOM % 2 )); then pair="[${ids[$i]}, ${ids[$((i+1))]}]"; else pair="[${ids[$((i+1))]}, ${ids[$i]}]"; fi
  '"$MYSQL"' -N -B bookmyshow -e "CALL sp_hold_seats(1 + {} % 3, '"$SHOW"', \"$pair\", UUID(), 10, @b, @r); SELECT @r;" 2>&1
' > /tmp/t2.out || true   # a client that lost a deadlock exits non-zero; counted below
WINNERS=$(grep -c '^HELD$' /tmp/t2.out || true)
DEADLOCKS=$(grep -c 'Deadlock' /tmp/t2.out || true)
echo "  info  $WINNERS holds succeeded, $DEADLOCKS deadlocks detected and rolled back by InnoDB"
check "seat in two live bookings" 0 "$(q "
  SELECT COUNT(*) FROM (
    SELECT bs.show_seat_id FROM booking_seat bs
    JOIN booking b USING (booking_id)
    JOIN show_seat ss USING (show_seat_id)
    WHERE ss.show_id = $SHOW AND b.status = 'PENDING'
    GROUP BY bs.show_seat_id HAVING COUNT(*) > 1) x")"
check "held seats = 2 x successful holds (incl. test 1)" "$(( (WINNERS + 1) * 2 ))" \
      "$(q "SELECT COUNT(*) FROM show_seat WHERE show_id = $SHOW AND status = 'HELD'")"
check "half-held bookings (not all seats held)" 0 "$(q "
  SELECT COUNT(*) FROM booking b
  WHERE b.status = 'PENDING' AND EXISTS (
    SELECT 1 FROM booking_seat bs JOIN show_seat ss USING (show_seat_id)
    WHERE bs.booking_id = b.booking_id AND (ss.status <> 'HELD' OR ss.version <> bs.held_version))")"

# ---------------------------------------------------------------------
echo
echo "Test 3: the gateway delivers the same payment.captured webhook 100 times concurrently"
BOOKING=$(q "SELECT bs.booking_id FROM booking_seat bs JOIN show_seat ss USING (show_seat_id)
             WHERE ss.show_id = $SHOW AND ss.seat_id = $(seat B 3)")
q "INSERT INTO payment (booking_id, gateway, gateway_order_id, amount)
   SELECT $BOOKING, 'RAZORPAY', 'order_LOADTEST_1', SUM(price) FROM booking_seat WHERE booking_id = $BOOKING"
seq 1 100 | xargs -P "$PARALLEL" -I{} \
  $MYSQL -N -B bookmyshow -e "CALL sp_handle_payment_webhook('RAZORPAY', 'order_LOADTEST_1', 'evt_LOADTEST_1', 'payment.captured', @r); SELECT @r;" \
  > /tmp/t3.out || true
check "CONFIRMED results"         1  "$(grep -c '^CONFIRMED$' /tmp/t3.out || true)"
check "DUPLICATE_IGNORED results" 99 "$(grep -c '^DUPLICATE_IGNORED$' /tmp/t3.out || true)"
check "webhook rows stored"       1  "$(q "SELECT COUNT(*) FROM payment_webhook_event WHERE gateway_event_id = 'evt_LOADTEST_1'")"
check "booking status"   CONFIRMED   "$(q "SELECT status FROM booking WHERE booking_id = $BOOKING")"
check "B3/B4 booked"             2   "$(q "SELECT COUNT(*) FROM show_seat WHERE show_id = $SHOW AND seat_id IN ($(seat B 3), $(seat B 4)) AND status = 'BOOKED'")"

echo
if (( FAILED )); then echo "SOME CHECKS FAILED"; exit 1; else echo "ALL CHECKS PASSED"; fi
