#!/bin/bash
# How long until a copy of the database has its sessions back in place: a
# clone, against the way without CRIU, which is a copy of a cleanly stopped
# data directory, a normal Postgres start and the session files run again.
#
# shop is the test template, alice inside her transaction and bob waiting
# for her lock. heavy is an empty database and one session with a big
# indexed temp table.
set -euo pipefail
cd "$(dirname "$0")"

export MIDFLIGHT_HOME
MIDFLIGHT_HOME=$(mktemp -d /var/tmp/midflight-bench.XXXXXX)
chmod 755 "$MIDFLIGHT_HOME"
PGBIN=${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -n 1 || true)}
P=$MIDFLIGHT_HOME/plain

ms() { date +%s%3N; }
as_pg() { setpriv --reuid postgres --regid postgres --init-groups "$@"; }
plain() { "$PGBIN/psql" -X -q -At -v ON_ERROR_STOP=1 -h "$P" -U postgres "$@"; }
stop_plain() { as_pg "$PGBIN/pg_ctl" -D "$1" -m "$2" -w stop >/dev/null; }

cleanup() {
	./midflight drop c 2>/dev/null || true
	./midflight forget shop 2>/dev/null || true
	./midflight forget heavy 2>/dev/null || true
	stop_plain "$P/c" immediate 2>/dev/null || true
	rm -rf "$MIDFLIGHT_HOME"
}
trap cleanup EXIT

./midflight template shop test/seed.sql test/alice.sql test/bob.sql >/dev/null 2>&1
./midflight template heavy "" test/heavy.sql >/dev/null 2>&1

# The cleanly stopped data directories to copy: one seeded, one empty.
mkdir "$P"
mkfifo "$P/alice.in" "$P/bob.in" "$P/heavy.in"
chown postgres: "$P"
for c in shop heavy; do
	as_pg "$PGBIN/initdb" -D "$P/$c" -A trust --locale=C --encoding=UTF8 >/dev/null
	echo "listen_addresses = ''" >>"$P/$c/postgresql.conf"
	as_pg "$PGBIN/pg_ctl" -D "$P/$c" -o "-k $P" -w -l "$P/log" start >/dev/null
	[ "$c" != shop ] || plain -f test/seed.sql
	plain -c checkpoint
	stop_plain "$P/$c" fast
done

# A session that stays connected, like the ones in a clone. psql itself and
# not the function, so that $! is the process to kill later.
session() {
	PGAPPNAME=$1 "$PGBIN/psql" -X -q -At -h "$P" -U postgres <>"$P/$1.in" >"$P/$1.out" 2>&1 &
	pids+=($!)
	cat "test/$1.sql" >"$P/$1.in"
}

replay_shop() {
	session alice
	# Her last statement fetches five rows.
	until [ "$(wc -l <"$P/alice.out")" -ge 5 ]; do
		sleep 0.01
	done
	session bob
	until [ "$(plain -c "select count(*) from pg_stat_activity where application_name = 'bob' and wait_event_type = 'Lock'")" = 1 ]; do
		sleep 0.01
	done
}

replay_heavy() {
	session heavy
	echo '\echo done' >"$P/heavy.in"
	until grep -qx done "$P/heavy.out"; do
		sleep 0.01
	done
}

for c in shop heavy; do
	for i in $(seq 10); do
		t0=$(ms)
		./midflight clone "$c" c >/dev/null
		t1=$(ms)
		./midflight drop c

		t2=$(ms)
		cp -a --reflink=auto "$P/$c" "$P/c"
		as_pg "$PGBIN/postgres" -D "$P/c" -k "$P" >/dev/null 2>&1 &
		until "$PGBIN/pg_isready" -q -h "$P" -U postgres; do
			sleep 0.02
		done
		pids=()
		"replay_$c"
		t3=$(ms)
		# psql sits in a read on its FIFO and wouldn't notice that the server left.
		kill "${pids[@]}"
		# Waits until the backends are gone as well, they still write to the directory.
		stop_plain "$P/c" immediate
		wait
		rm -rf "$P/c"

		echo "$c run $i: clone $((t1 - t0)) ms, copy, start and replay $((t3 - t2)) ms"
	done
done
