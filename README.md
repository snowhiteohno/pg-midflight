# pg-midflight

A small tool that uses [CRIU](https://criu.org) to checkpoint a PostgreSQL
that has sessions in the middle of things, and to restore copies of it.

```
# ./midflight template shop test/seed.sql test/alice.sql test/bob.sql
# ./midflight clone shop a
# ./midflight clone shop b
# ./midflight tell a alice 'commit;'
# ./midflight tell b alice 'rollback;'
```

`alice.sql` opens a transaction, updates a row and stops there. `bob.sql`
wants the same row and gets stuck behind her lock. `template` checkpoints
that. Clones `a` and `b` both start from it, and here alice commits in one
and rolls back in the other.

I wrote this to learn CRIU on something with real state. It's an exercise,
not a product.

## What it's good for, and what not

If you copy a data directory and start Postgres on it, you get the data
back but not the sessions. Some of that Postgres can do on its own: a
prepared transaction (`PREPARE TRANSACTION`) is on disk and keeps its
locks across a restart.

What only lives in the processes:

- temp tables
- cursors and where they are
- session prepared statements
- a session that's already waiting in a lock queue

A clone has all of these. The test checks each one.

But be fair to the boring way: every state this tool can checkpoint was
made by running a script, so you can also just run the script again.
`./bench.sh` does both, ten times each, for two templates. `shop` is the
one from above. `heavy` is an empty database and one session that has a
temp table of 1.5 million rows with an index on it. Two rounds on my
machine:

| template | `midflight clone` | copy, start Postgres, run the session files again |
|---|---|---|
| shop | 180 to 236 ms | 162 to 224 ms |
| heavy | 162 to 692 ms | 2276 to 2728 ms |

For shop it's a tie, alice and bob are quick to put back. For heavy the
clone is about ten times faster, even with its two slow runs (341 and
692 ms, the rest stayed under 260). Nobody has to fill the table and
build the index again. A clone costs what there is to copy, not what it
took to get there.

## What's in a checkpoint

`./state.py` reads the images with pycriu. For the template above it
prints this (the file counts move by one or two between runs):

```
11 processes
145 entries in files.img, 71 of them open, in 101 fd slots
  EVENTPOLL 10
  FIFO      2
  PIPE      2
  REG       44
  SIGNALFD  8
  UNIXSK    5
1 pipe(s)
  unix socket, listening at /var/lib/midflight/live/run/.s.PGSQL.5432
  unix socket, connected
  unix socket, connected at /var/lib/midflight/live/run/.s.PGSQL.5432
  unix socket, connected
  unix socket, connected at /var/lib/midflight/live/run/.s.PGSQL.5432
shared memory /dev/zero, 142.6 MiB
  61.2 MiB of it saved in pagemap-shmem-327106.img
System V segment, 56 bytes
```

The 11 processes are a shell, the postmaster, its five helpers, two `psql`
and the two backends that serve them. The 5 sockets are the listening one
and both ends of the two connections. The pipe has two ends, so it's there
twice. The images are 88 MB, the data directory 199 MB.

## How it works

**Same path, different files.** CRIU opens files again by their path, and
two clones can't both have the same data directory. So each instance has
its own directory, bind mounted at `$MIDFLIGHT_HOME/live` in its own mount
namespace.

**Template.** `initdb`, then a small script (`init.sh`) started with
`setsid unshare --mount --ipc`. It starts Postgres and one `psql` per
session file. Each `psql` reads from a FIFO, so it stays connected and can
get more SQL later. Then the dump:

```
nsenter -t $pid -m -- criu dump -t $pid -D img -o dump.log -v4
```

- `nsenter -m`: CRIU is in the same mount namespace as the tree, so it
  doesn't dump mounts.
- The tree is in another IPC namespace than CRIU, so CRIU dumps that one,
  with the System V segment in it.
- No `--shell-job`. `setsid` and the redirects make sure nothing has a
  terminal.
- No `--tcp-established`. Postgres only listens on a unix socket.
- No `--leave-running`. CRIU kills the tree, so the files can't change
  after the dump.
- The `psql` clients are inside the tree. CRIU can't dump one end of a
  stream connection. With a `psql` from outside connected, the dump fails:

  ```
  Error (criu/sk-unix.c:893): unix: External socket is used. Consider using --ext-unix-sk option.
  ```

  and with that option, which is for datagram sockets:

  ```
  Error (criu/sk-unix.c:900): unix: Can't dump half of stream unix connection.
  ```

**Clone.** Copy the instance directory, then:

```
unshare --mount --pid --fork --kill-child --mount-proc sh -c \
	"mount --bind $clone/inst $MIDFLIGHT_HOME/live && exec criu restore -D img -W $clone -o restore.log -v4"
```

- New PID namespace, because every clone wants the same PIDs.
- No `-d`. CRIU stays as the init of the PID namespace, so killing it
  takes the whole clone down.
- `unshare` makes two namespaces and CRIU makes two more from the images:
  IPC and time. That's why the System V segment can have the same key in
  every clone.
- The mount namespace is private because util-linux `unshare` makes it so
  by default.

CRIU ships `scripts/criu-ns`, which does the same PID and mount namespace
setup for a restore. I didn't use it because the bind mount has to happen
in between.

**Tell.** Writes the SQL into the session's FIFO with an `\echo` of a
marker behind it and waits for the marker. Exit status 1 means Postgres
reported an error, 2 means the session now waits for a lock. A statement
that fails after its call returned shows up with the next call, marked as
from an earlier statement, and doesn't change that call's status.

## Failures on the way

The first version was just a seeded Postgres with no sessions, and it took
five tries to get through dump and restore. I hit these on a development
build of CRIU. The lines below are from doing each one again on CRIU
4.3.1, by taking the fix out.

**1. Dump: `can't dump unprivileged task whose /proc doesn't belong to it`**

```
pie: 1: Error (criu/pie/parasite.c:655): can't dump unprivileged task whose /proc doesn't belong to it
pie: 1: Error (criu/pie/parasite.c:671): Can't get /proc fd
```

I had started Postgres with `unshare --pid --fork` and no `--mount-proc`.
`pie:` means the message is from the parasite code running inside the
task, and `1` is its PID in there. `get_proc_fd()` compares `/proc/self`
with `getpid()`. With the old `/proc` they don't match, so it tries to
mount a new one, and as the `postgres` user that's `EPERM`. I dropped the
PID namespace for the dump. It's made at restore, where I need it anyway
(see 5).

**2. Restore: `Can't open file ... on restore`**

```
197: Error (criu/files-reg.c:2354): Can't open file var/tmp/cap/live/log on restore: No such file or directory
197: Error (criu/files.c:1235): Unable to open fd=1 id=0x34
```

`fd=1` of the postmaster is its log file. I was copying only the data
directory for a clone, and the log was next to it. Now everything the
tree has open is in one directory and the clone copies all of it.

**3. Dump: `doesn't live in IPC ns`**

```
Error (criu/cr-dump.c:480): Task 367 with SysVIPC shmem map @7760b99f3000 doesn't live in IPC ns
```

I didn't expect System V here, Postgres moved its shared memory to
`mmap()` long ago. But it still keeps one tiny segment attached.
`check_sysvipc_map_dump()` wants the IPC namespace dumped too, because
that's where CRIU saves such segments. So `unshare --ipc`.

**4. Dump: `doesn't have a proper root mount`**

```
Error (criu/mount.c:775): mnt: 5417:./etc/resolv.conf doesn't have a proper root mount
```

Without `nsenter -m`, CRIU sees the tree in another mount namespace and
tries to dump all its mounts. I work in a Docker container, and it trips
over the bind mount Docker makes for `/etc/resolv.conf`. I don't want
mounts in the images at all, the tool sets them up itself, so CRIU goes
into the namespace.

**5. Second restore: `Can't fork for 599: File exists`**

```
Error (criu/cr-restore.c:1245): Can't fork for 599: File exists
```

The first clone restored fine without a PID namespace. The second wants
the same PIDs. So every clone gets its own PID namespace.

**6. No error at all.** Everything passed, and then I compared
`/proc/<pid>/maps` of the two restored postmasters:

```
clone a: 701752cb7000-701752cbe000 rw-s 00000000 00:88 44   /dev/shm/PostgreSQL.4199326476
clone b: 701752cb7000-701752cbe000 rw-s 00000000 00:88 44   /dev/shm/PostgreSQL.4199326476
```

Same file, same inode. Two clones were sharing memory. That's the dynamic
shared memory of Postgres, a POSIX segment by default. For CRIU it's a
mapping of a file, and the file is opened again by path. `/dev/shm` is the
same for everyone. The IPC namespace doesn't help, it only covers System V
objects and POSIX message queues. With `dynamic_shared_memory_type = mmap`
the segment is a file in the data directory, and each clone has its own:

```
clone a: ... 00:61 4101161   /var/tmp/cap/live/data/pg_dynshmem/mmap.3930350510
clone b: ... 00:61 4102174   /var/tmp/cap/live/data/pg_dynshmem/mmap.3930350510
```

The test checks this now.

## Message queues

Postgres doesn't use POSIX message queues, so this project never ran into
them. They're what I want to work on in CRIU, which can't checkpoint
them yet
([#2285](https://github.com/checkpoint-restore/criu/issues/2285)).
`test/mqprobe.py` opens a queue and waits. `criu dump` on it says:

```
Error (criu/files-reg.c:1790): Can't lookup mount=6528 for fd=3 path=/midflight-probe
```

CRIU takes the descriptor for a regular file and then can't find where
that file lives. Nothing in the line says "message queue".

What I take from this project to that one:

- Failures 1 to 5 each pointed at the thing that was wrong. This line
  points at a descriptor and a path, and you have to know that the path
  is the name of a queue.
- Failure 6 was a named kernel object that two clones shared without
  anyone noticing. A queue is a named kernel object too. It lives in the
  IPC namespace, so each clone would get its own, but only if the queue
  is made again there, with its messages in order, before the processes
  that hold it are restored.
- Everything in this checkpoint could be read from outside: memory, files,
  sockets. The messages in a queue can't, reading one takes it out. So
  that project starts in the kernel, with a way to look without taking.

## Limits

- Needs root, for the namespaces, the mounts and switching users.
- It can only checkpoint a Postgres it started itself, with sessions that
  are `psql` reading a FIFO. A real application would have to run inside
  the tree.
- A session can only be checkpointed when it's idle or waiting for a lock.
- The moment doesn't stay fresh. Postgres keeps timeouts as wall clock
  times, so a session with `lock_timeout` set gets cancelled right after a
  late restore. `now()` in an open transaction is still the old time.
- Clones are the same in more ways than you may want: same system
  identifier, same PIDs, same random state in the restored sessions.
- Don't point `pg_ctl` or a second `postgres` at a clone's directory from
  outside. They can't see the running one and will damage it.
- The images name the Postgres binary and libraries by path, so a
  template doesn't survive a package upgrade. I haven't tried a reboot.
- A clone copies the whole data directory. Tablespaces are refused,
  they'd be shared.
- Kill the tool with SIGKILL during `template` and the instance keeps
  running until the next `template` for that name.
- One `tell` takes up to 4 kB of SQL. An open quote in it hangs the
  session for good.
- The socket and the session files are for root and the `postgres` user
  only, since authentication is `trust`.
- `tell` needs psql 13 or newer. It uses `\warn` to tell its own errors
  from late ones of an earlier statement.
- Tested only in a privileged Docker container: Ubuntu 24.04, PostgreSQL
  16, CRIU 4.3.1, kernel 7.0, x86_64.

## Running the test

```
make docker-test
```

builds an image with Postgres and CRIU and runs the test in a privileged
container. GitHub Actions does the same on every push. With both
installed, `sudo make test` should work too, but I only ran it in the
container.
