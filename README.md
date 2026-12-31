# pg-midflight

Checkpoint a running PostgreSQL with [CRIU](https://criu.org) in the middle
of a transaction, then restore as many copies of that exact moment as you
want.

```
# ./midflight template shop test/seed.sql test/alice.sql test/bob.sql
# ./midflight clone shop a
# ./midflight clone shop b
# ./midflight tell a alice 'commit;'
# ./midflight tell b alice 'rollback;'
```

`alice.sql` opens a transaction, updates a row and stops there. `bob.sql`
tries to update the same row and gets stuck behind her lock. The template
is that moment, frozen. Clones `a` and `b` both start from it, and here the
transaction is committed in one and rolled back in the other.

## The problem

A backup, a filesystem snapshot or `CREATE DATABASE ... TEMPLATE` keep what
is on disk. Start Postgres on such a copy and it runs crash recovery: open
transactions are rolled back and every session is gone, together with its
locks, temp tables, cursors and prepared statements.

Sometimes that lost part is what you need:

- a concurrency bug that needs two sessions in a certain state, one waiting
  for the other, and you want to try it again and again from that point
- a long transaction (a migration, a bulk fix) that you want to commit in a
  copy first and look at the result

None of this state can be rebuilt from the files. It lives in the memory
of the server processes and of the clients connected to them, so the only
way to copy it is to copy the processes. That is what CRIU does.

## What gets checkpointed

This is the template from the test, read back from the CRIU images:

- 11 processes in one tree: a shell as the root, the postmaster, its five
  background processes, two `psql` clients and the two backends serving
  them
- the main shared memory of Postgres, a 143 MB shared anonymous mapping
  that all server processes have mapped. CRIU saves it once, and only the
  61 MB that were touched
- a System V shared memory segment of 56 bytes that Postgres keeps as a
  lock on its data directory
- 5 unix sockets: the listening one and both ends of the two client
  connections
- 2 FIFOs the clients read their SQL from, 10 epoll and 8 signalfd
  descriptors, 2 pipes and 120 open regular files
- inside that memory: an uncommitted update, the row lock for it, a
  session sleeping in the lock queue, a temp table, a prepared statement
  and a cursor that has returned 5 rows so far

The images are 88 MB.

## How it works

**One path for every instance.** CRIU restores open files by path, and
Postgres has its data directory, log and socket open. Two clones can't
share those. So the files of an instance live in their own directory, and
that directory is bind mounted at `$MIDFLIGHT_HOME/live` in a private mount
namespace. Every process tree sees the same path and gets different files.

**Template.** `midflight template` runs `initdb`, then starts a small
shell script (`init.sh`) with `unshare --mount --ipc` and `setsid`. The
script starts Postgres and one `psql` per session file. Each `psql` has a
FIFO as its input, so it stays connected and can be given more SQL later.
The seed is loaded, the session files are sent, and then the tree is
dumped:

```
nsenter -t $pid -m -- criu dump -t $pid -D img -o dump.log -v4
```

- `nsenter -m` puts CRIU in the mount namespace of the tree. Then both are
  in the same one and CRIU doesn't dump mounts at all.
- The tree is in another IPC namespace than CRIU, so CRIU dumps that
  namespace with the System V segment in it.
- No `--shell-job`: because of `setsid` and the redirects, nothing in the
  tree has a terminal.
- No `--tcp-established`: Postgres only listens on a unix socket.
- No `--ext-unix-sk`: both ends of every connection are inside the tree.
  This is why the clients are children of `init.sh` and not started by the
  tool from outside.
- No `--leave-running`: CRIU kills the tree after the dump, so the data
  directory can't change after the images were taken.

**Clone.** `midflight clone` copies the instance directory
(`cp -a --reflink=auto`) and restores into it:

```
unshare --mount --pid --fork --mount-proc sh -c \
	"mount --bind $clone $MIDFLIGHT_HOME/live && exec criu restore -D img -W $clone -o restore.log -v4"
```

- The new PID namespace is there because every clone wants the same
  process IDs.
- CRIU is not detached (`-d`). It is the init of the PID namespace and
  stays the parent of the restored tree, so killing it stops the clone and
  the kernel cleans up everything in it.
- `-W` keeps the restore log with the clone.

**Tell.** `midflight tell CLONE SESSION SQL` writes the SQL into the FIFO
of that session, followed by an `\echo` of a marker, and waits until the
marker shows up in the session's output. If the session ends up waiting
for a lock instead, it says so and returns.

## Failures on the way

The first version was a seeded Postgres without sessions. Getting even
that through dump and restore took five tries. The log lines are the ones
I got, with the paths and PIDs of that run.

**1. Dump: `can't dump unprivileged task whose /proc doesn't belong to it`**

```
pie: 1: Error (criu/pie/parasite.c:675): can't dump unprivileged task whose /proc doesn't belong to it
Error (criu/cr-dump.c:1494): Can't get proc fd (pid: 3490)
```

I had started Postgres with `unshare --pid --fork` and no `--mount-proc`.
The `pie:` prefix says the message comes from the parasite code that CRIU
runs inside the task. `get_proc_fd()` in `criu/pie/parasite.c` reads
`/proc/self` and compares it with `getpid()`. In a new PID namespace with
the old `/proc` they differ (the `1` after `pie:` is the PID the task has
in its namespace), so the parasite tries to mount a fresh `/proc`, and as
the `postgres` user it gets `EPERM`. I dropped the PID
namespace on the dump side. The tree is dumped with its host PIDs and the
PID namespace is made at restore, where it is needed anyway (see 5).

**2. Restore: `Can't open file var/lib/pgsnap/live/log on restore`**

```
4023: Error (criu/files-reg.c:2376): Can't open file var/lib/pgsnap/live/log on restore: No such file or directory
4023: Error (criu/files.c:1245): Unable to open fd=1 id=0x2e
```

`fd=1` of task 4023, the postmaster, is its stdout, which I had sent to a
log file next to the data directory. I was only copying the data directory
for a clone. Now everything the tree has open is in one instance directory
and the clone is a copy of all of it.

**3. Dump: `doesn't live in IPC ns`**

```
Error (criu/cr-dump.c:484): Task 5887 with SysVIPC shmem map @744b2d4a7000 doesn't live in IPC ns
```

I didn't expect System V IPC here, since Postgres moved its shared memory
to `mmap()` long ago. But it still creates one tiny segment and keeps it
attached. `check_sysvipc_map_dump()` only lets such a mapping through when
the IPC namespace is dumped too, since CRIU saves System V segments as
part of their namespace. Hence `unshare --ipc`. The segment shows up in
`ipcns-shm-*.img` with a size of 56 bytes.

**4. Dump: `doesn't have a proper root mount`**

```
Error (criu/mount.c:753): mnt: 5302:./etc/resolv.conf doesn't have a proper root mount
```

This is what happens without `nsenter -m`. CRIU sees that the tree is in
another mount namespace than itself and starts dumping all mounts in it.
I work in a Docker container, and there it trips over the bind mounts
Docker makes for files like `/etc/resolv.conf`. The mounts of the tree are nothing I want
in the images, the tool sets them up itself. With CRIU inside the same
mount namespace there is no mount dump.

**5. Second restore: `Can't fork for 6356: File exists`**

```
Error (criu/cr-restore.c:1281): Can't fork for 6356: File exists
```

The first clone restored fine without a PID namespace. The second one
wants the same PIDs and they are taken by the first. Every clone now gets
its own PID namespace.

**6. And one that no log showed.** With everything passing I compared
`/proc/<pid>/maps` of the two restored postmasters and both had the same
`/dev/shm/PostgreSQL.<n>` mapped, same inode. That is the dynamic shared
memory segment of Postgres, a POSIX one by default, and `/dev/shm` is a
filesystem, so neither the IPC namespace nor the copy of the data
directory separates it. Two clones were sharing memory. Setting
`dynamic_shared_memory_type = mmap` moves the segment into the data
directory, and the same check now shows a different inode per clone.

## Is it faster than copying the data directory?

No, and it isn't the point. `./bench.sh` compares a clone with the plain
way, which is copying a cleanly stopped data directory and starting
Postgres on it. With the 199 MB data directory from the test, ten runs
each:

| | until the server answers |
|---|---|
| `midflight clone` (copy + CRIU restore) | 157 to 176 ms |
| copy + `postgres` start | 144 to 171 ms |

Most of both is the copy. Postgres starts fast, so if all you need is the
data, use the plain way. CRIU is for the state the plain way loses.

## Limits

- Needs root and runs on one machine. The images refer to the Postgres
  binary and libraries by path, so a template doesn't survive a package
  upgrade.
- A clone copies the whole data directory. On a filesystem without
  reflinks this grows with the database.
- The template is gone after the dump. Clones are the only way back to it.
- Sessions are `psql` processes fed through FIFOs. A real application
  can't be captured this way unless it runs inside the tree.
- Authentication is `trust` on a unix socket. This is a tool for test
  machines.
- Tested on x86_64 with Ubuntu 24.04, PostgreSQL 16 and CRIU 4.3.1.

## Running the test

```
make docker-test
```

builds an image with Postgres and CRIU and runs the test in a privileged
container. If you have both installed, `sudo make test` runs it directly.
Set `CRIU` or `PGBIN` if they are somewhere unusual.

The test builds the template from the example above, restores two clones
and checks that both have the open transaction, the waiting session, the
temp table, the prepared statement and the cursor position. Then it
commits in one clone, rolls back in the other, and checks that the waiting
session went on in both and that the two ended up with different data.
