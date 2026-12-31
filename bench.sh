#!/bin/bash
# How long until a copy of the seeded database answers: a CRIU restore against
# a copy of a cleanly stopped data directory with a normal Postgres start.
set -euo pipefail
cd "$(dirname "$0")"

export MIDFLIGHT_HOME
MIDFLIGHT_HOME=$(mktemp -d /var/tmp/midflight-bench.XXXXXX)
chmod 755 "$MIDFLIGHT_HOME"
PGBIN=${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -n 1 || true)}
P=$MIDFLIGHT_HOME/plain
trap 'pkill -9 -f "$P" || true; ./midflight drop c 2>/dev/null || true; rm -rf "$MIDFLIGHT_HOME"' EXIT

ms() { date +%s%3N; }
as_pg() { setpriv --reuid postgres --regid postgres --init-groups "$@"; }

./midflight template shop test/seed.sql >/dev/null

mkdir "$P"
chown postgres: "$P"
as_pg "$PGBIN/initdb" -D "$P/tmpl" -A trust >/dev/null
echo "listen_addresses = ''" >>"$P/tmpl/postgresql.conf"
as_pg "$PGBIN/pg_ctl" -D "$P/tmpl" -o "-k $P" -w -l "$P/log" start >/dev/null
"$PGBIN/psql" -X -q -h "$P" -U postgres -f test/seed.sql -c checkpoint
as_pg "$PGBIN/pg_ctl" -D "$P/tmpl" -m fast -w stop >/dev/null

for i in 1 2 3 4 5; do
	t0=$(ms)
	./midflight clone shop c >/dev/null
	t1=$(ms)
	./midflight drop c

	t2=$(ms)
	cp -a --reflink=auto "$P/tmpl" "$P/c"
	as_pg "$PGBIN/postgres" -D "$P/c" -k "$P" >/dev/null 2>&1 &
	until "$PGBIN/pg_isready" -q -h "$P" -U postgres; do sleep 0.02; done
	t3=$(ms)
	# Waits until the children are gone as well, they still write to the directory.
	as_pg "$PGBIN/pg_ctl" -D "$P/c" -m immediate -w stop >/dev/null
	rm -rf "$P/c"

	echo "run $i: criu restore $((t1 - t0)) ms, copy and start $((t3 - t2)) ms"
done
