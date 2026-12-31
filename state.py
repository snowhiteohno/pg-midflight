#!/usr/bin/env python3
"""Print what a template's CRIU images hold: ./state.py TEMPLATE_DIR/img"""
import collections
import glob
import sys

import pycriu

img = sys.argv[1]


def load(name):
    with open(name, "rb") as f:
        return pycriu.images.load(f)["entries"]


def mib(n):
    return "%.1f MiB" % (n / 2**20)


print(len(load(img + "/pstree.img")), "processes")

# files.img has one entry per file object. Not all of them are open files:
# mappings, working directories and roots point there too. What is open is
# what the fd tables in fdinfo-*.img point at.
files = {e["id"]: e for e in load(img + "/files.img")}
slots = [e for name in glob.glob(img + "/fdinfo-*.img") for e in load(name)]
opened = collections.Counter(files[i]["type"] for i in {e["id"] for e in slots})
print(len(files), "entries in files.img,", sum(opened.values()), "of them open, in", len(slots), "fd slots")
for kind, n in sorted(opened.items()):
    print("  %-9s %d" % (kind, n))

# Both ends of a pipe are entries of their own with the same pipe_id.
pipes = {e["pipe"]["pipe_id"] for e in files.values() if e["type"] == "PIPE"}
print(len(pipes), "pipe(s)")
for e in files.values():
    if e["type"] == "UNIXSK":
        name = e["usk"].get("name", "").replace("=00", "")
        print("  unix socket, %s%s" % ("listening" if e["usk"]["state"] == 10 else "connected", name and " at " + name))

for name in glob.glob(img + "/memfd.img"):
    for e in load(name):
        print("shared memory %s, %s" % (e["name"], mib(e["size"])))
for name in glob.glob(img + "/pagemap-shmem-*.img"):
    pages = sum(e.get("nr_pages", 0) for e in load(name)[1:])
    # The System V segment has a pagemap as well, a single page.
    if pages > 1:
        print("  %s of it saved in %s" % (mib(pages * 4096), name.rsplit("/", 1)[1]))
for name in glob.glob(img + "/ipcns-shm-*.img"):
    for e in load(name):
        print("System V segment, %d bytes" % e["size"])
