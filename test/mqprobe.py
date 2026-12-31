# Opens a POSIX message queue, puts one message in and waits. For trying
# what criu dump says about such a process, see the README.
import ctypes, os, time
rt = ctypes.CDLL("librt.so.1", use_errno=True)
rt.mq_open.restype = ctypes.c_int
fd = rt.mq_open(b"/midflight-probe", os.O_CREAT | os.O_RDWR, 0o600, None)
assert fd >= 0, os.strerror(ctypes.get_errno())
assert rt.mq_send(fd, b"hello", 5, 1) == 0
print("queue open as fd", fd, flush=True)
time.sleep(600)
