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
	./midflight forget shop 2>/dev/null || true
	./midflight forget broken 2>/dev/null || true
	./midflight forget odd 2>/dev/null || true
	rm -rf "$MIDFLIGHT_HOME"
}
trap cleanup EXIT

fail() {
	echo "FAIL: $*"
	exit 1
}

# is WHAT EXPECTED COMMAND...: the command has to work and print EXPECTED.
is() {
	local what=$1 want=$2 got
	shift 2
	got=$("$@" 2>&1) || fail "$what: failed with '$got'"
	[ "$got" = "$want" ] || fail "$what: expected '$want', got '$got'"
}

# status WHAT EXPECTED COMMAND...: the command has to exit with EXPECTED.
status() {
	local what=$1 want=$2 got=0
	shift 2
	"$@" >/dev/null 2>&1 || got=$?
	[ "$got" = "$want" ] || fail "$what: expected exit status $want, got $got"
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

listed() { ./midflight list | grep "$1"; }

# The init of clone $1's PID namespace, and all processes in the namespace.
init_of() { cut -d' ' -f1 "$MIDFLIGHT_HOME/clones/$1/init"; }
pids_of() { pgrep --ns "$(init_of "$1")" --nslist pid; }

# Device, inode and path of every file that a process of clone $1 has mapped
# shared. A SysV segment has the same ones in every IPC namespace, so those
# are left to the namespace check.
shared_files() {
	local p
	for p in $(pids_of "$1"); do
		awk '$2 ~ /s/ && $5 != 0 && $6 !~ /^\/SYSV/ { print $4, $5, $6 }' "/proc/$p/maps" 2>/dev/null || true
	done | sort -u
}

# The locale of the caller is not the template's business, not even one
# that doesn't exist here.
LANG=xx_YY.UTF-8 ./midflight template shop test/seed.sql test/alice.sql test/bob.sql
./midflight clone shop a >/dev/null
./midflight clone shop b >/dev/null

for c in a b; do
	is "$c: seeded orders" 500000 q "$c" 'select count(*) from orders'
	is "$c: Postgres talks English" C q "$c" 'show lc_messages'
	is "$c: alice's update is not committed" 'customer 1' name "$c"
	is "$c: alice is inside her transaction" 'idle in transaction' \
		q "$c" "select state from pg_stat_activity where application_name = 'alice'"
	is "$c: bob waits for a lock" Lock \
		q "$c" "select wait_event_type from pg_stat_activity where application_name = 'bob'"
	is "$c: one lock is not granted" 1 q "$c" 'select count(*) from pg_locks where not granted'

	# What lived only in alice's backend is still there.
	is "$c: temp table" 42 ./midflight tell "$c" alice 'select count(*) from scratch;'
	is "$c: prepared statement" 391 ./midflight tell "$c" alice 'execute cheap(1);'
	is "$c: cursor goes on after row 5" 6 ./midflight tell "$c" alice 'fetch 1 from cur;'
	status "$c: tell says that bob is waiting" 2 ./midflight tell "$c" bob "select 'bob is back';"
done

# A restored server never went through startup: both clones report the start
# time of the template's postmaster.
is "one postmaster, two copies" "$(q a 'select pg_postmaster_start_time()')" q b 'select pg_postmaster_start_time()'

# The clones share no memory. With the default dynamic_shared_memory_type
# they both map the same file in /dev/shm, see the README.
[ -n "$(shared_files a)" ] || fail "found no shared mappings in clone a, the check below is blind"
both=$(comm -12 <(shared_files a) <(shared_files b))
[ -z "$both" ] || fail "both clones have mapped: $both"
[ "$(readlink "/proc/$(pids_of a | tail -n 1)/ns/ipc")" != "$(readlink "/proc/$(pids_of b | tail -n 1)/ns/ipc")" ] ||
	fail "the clones are in one IPC namespace"

# The same moment, two endings. A statement without its semicolon runs too.
./midflight tell a alice 'commit'
./midflight tell b alice 'rollback;'
wait_name a 'renamed + bob'
wait_name b 'customer 1 + bob'
is "a: what bob printed while he waited comes with his next call" "bob is back" ./midflight tell a bob ''

# A statement that fails after its call returned is not the next call's fault.
./midflight tell a alice "begin; insert into customers values (0, 'first', 'first');"
status "a: bob waits behind alice's insert" 2 ./midflight tell a bob "insert into customers values (0, 'second', 'second');"
./midflight tell a alice 'commit;'
until [ "$(q a "select state from pg_stat_activity where application_name = 'bob'")" = idle ]; do
	sleep 0.02
done
late=$(./midflight tell a bob 'select 7;' 2>&1) || fail "a: bob's late error was blamed on his next call: $late"
[[ $late == 7$'\n'*'duplicate key'* ]] || fail "a: expected 7 and bob's late error, got '$late'"

# What the sessions print is not for everybody.
for f in sessions/alice.out sessions/alice.in run; do
	! setpriv --reuid nobody --regid nogroup --clear-groups test -r "$MIDFLIGHT_HOME/clones/a/inst/$f" ||
		fail "nobody can read $f of clone a"
done

q a 'delete from orders where id > 10' >/dev/null
is "a: can write" 10 q a 'select count(*) from orders'
is "b: doesn't see a's changes" 500000 q b 'select count(*) from orders'

status "an SQL error" 1 ./midflight tell a alice 'select nope;'
status "a session that doesn't exist" 1 ./midflight tell a carol 'select 1;'
echo 'select nope;' >"$MIDFLIGHT_HOME/broken.sql"
status "a template whose session fails" 1 ./midflight template broken "" "$MIDFLIGHT_HOME/broken.sql"
is "the failed template is not listed" "template shop" listed '^template'
# The tool's own connections are called psql.
echo 'select 1;' >"$MIDFLIGHT_HOME/psql.sql"
timeout 60 ./midflight template odd "" "$MIDFLIGHT_HOME/psql.sql" >/dev/null || fail "a session called psql"
./midflight forget odd

# Only what was logged after the restore, the log starts as a copy of the template's.
seen=$(wc -l <"$MIDFLIGHT_HOME/templates/shop/inst/log")
for c in a b; do
	log=$MIDFLIGHT_HOME/clones/$c/inst/log
	[ -r "$log" ] || fail "clone $c has no log"
	# The errors asked for above.
	if tail -n "+$((seen + 1))" "$log" | grep -E "PANIC|FATAL|ERROR" | grep -Ev 'column "nope"|duplicate key'; then
		fail "Postgres in clone $c complained after restore"
	fi
done

# A clone doesn't outlive the unshare that holds its namespaces. Once it is
# dead it is not listed as running, and drop still removes it.
kill -9 "$(ps -o ppid= -p "$(init_of b)" | tr -d ' ')"
sleep 0.3
is "b is listed as stopped" "clone    b stopped $MIDFLIGHT_HOME/clones/b/inst/run" listed '^clone *b '
# The sessions of a clone outlive its Postgres, that's not running either.
kill -9 "$(pgrep --ns "$(init_of a)" --nslist pid -f 'postgres -D')"
while "$PGBIN/pg_isready" -q -h "$MIDFLIGHT_HOME/clones/a/inst/run" -U postgres; do
	sleep 0.02
done
is "a is listed as broken" "clone    a broken $MIDFLIGHT_HOME/clones/a/inst/run" listed '^clone *a '
./midflight drop a
./midflight drop b
./midflight forget shop

for p in /proc/[0-9]*; do
	[[ $(readlink "$p/cwd" 2>/dev/null) != "$MIDFLIGHT_HOME"/* ]] || fail "process ${p#/proc/} is left behind"
done

echo PASS
