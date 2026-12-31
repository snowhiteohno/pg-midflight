#!/bin/bash
# End to end test. Checkpoints a seeded Postgres with one session in the
# middle of a transaction and another one stuck behind its row lock, restores
# two copies, and finishes the transaction differently in each.
set -euo pipefail
cd "$(dirname "$0")"

export MIDFLIGHT_HOME
MIDFLIGHT_HOME=$(mktemp -d /var/tmp/midflight-test.XXXXXX)
chmod 755 "$MIDFLIGHT_HOME"
PGBIN=${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -n 1 || true)}

cleanup() {
	./midflight drop a 2>/dev/null || true
	./midflight drop b 2>/dev/null || true
	rm -rf "$MIDFLIGHT_HOME"
}
trap cleanup EXIT

fail() {
	echo "FAIL: $*"
	exit 1
}

# is WHAT EXPECTED COMMAND...: the command has to print EXPECTED.
is() {
	local what=$1 want=$2 got
	shift 2
	got=$("$@" 2>&1) || true
	[ "$got" = "$want" ] || fail "$what: expected '$want', got '$got'"
}

# A new connection to clone $1.
q() { "$PGBIN/psql" -X -At -h "$MIDFLIGHT_HOME/clones/$1/inst/run" -U postgres -c "$2"; }
name() { q "$1" 'select name from customers where id = 1'; }

# bob gets the row a moment after alice lets go of it.
wait_name() {
	local i
	for i in $(seq 250); do
		[ "$(name "$1")" = "$2" ] && return 0
		sleep 0.02
	done
	fail "clone $1: customer 1 is '$(name "$1")', expected '$2'"
}

./midflight template shop test/seed.sql test/alice.sql test/bob.sql
./midflight clone shop a >/dev/null
./midflight clone shop b >/dev/null

for c in a b; do
	is "$c: seeded orders" 500000 q "$c" 'select count(*) from orders'
	is "$c: alice's update is not committed" 'customer 1' name "$c"
	is "$c: alice is inside her transaction" 'idle in transaction' \
		q "$c" "select state from pg_stat_activity where application_name = 'alice'"
	is "$c: bob waits for a lock" Lock \
		q "$c" "select wait_event_type from pg_stat_activity where application_name = 'bob'"
	is "$c: one lock is not granted" 1 q "$c" 'select count(*) from pg_locks where not granted'
done

# A restored server never went through startup: both clones report the start
# time of the template's postmaster.
is "one postmaster, two copies" "$(q a 'select pg_postmaster_start_time()')" q b 'select pg_postmaster_start_time()'

# What lived only in alice's backend is still there.
is "a: temp table" 42 ./midflight tell a alice 'select count(*) from scratch;'
is "a: prepared statement" 391 ./midflight tell a alice 'execute cheap(1);'
is "a: cursor goes on after row 5" 6 ./midflight tell a alice 'fetch 1 from cur;'
is "b: cursor is at the same place" 6 ./midflight tell b alice 'fetch 1 from cur;'

# The same moment, two endings.
./midflight tell a alice 'commit;'
./midflight tell b alice 'rollback;'
wait_name a 'renamed + bob'
wait_name b 'customer 1 + bob'

q a 'delete from orders where id > 10' >/dev/null
is "a: can write" 10 q a 'select count(*) from orders'
is "b: doesn't see a's changes" 500000 q b 'select count(*) from orders'

# Only what was logged after the restore, the log starts as a copy of the template's.
seen=$(wc -l <"$MIDFLIGHT_HOME/templates/shop/inst/log")
for c in a b; do
	if tail -n "+$((seen + 1))" "$MIDFLIGHT_HOME/clones/$c/inst/log" | grep -E "PANIC|FATAL|ERROR"; then
		fail "Postgres in clone $c complained after restore"
	fi
done

./midflight drop a
./midflight drop b
! pgrep -f "$MIDFLIGHT_HOME/live" >/dev/null || fail "processes are left behind"

echo PASS
