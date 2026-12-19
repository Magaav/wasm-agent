"""Count IN_OPEN on the isolated journal without opening it ourselves."""
import ctypes
import os
import select
import struct
import sys
import time

lib = ctypes.CDLL(None, use_errno=True)
fd = lib.inotify_init1(os.O_CLOEXEC)
if fd < 0 or lib.inotify_add_watch(fd, os.fsencode(sys.argv[1]), 0x20 | 0x10) < 0:
    raise OSError(ctypes.get_errno(), 'journal watch failed')
# Start before chat. Do not count its mandatory first snapshot as idle.
print('armed', flush=True)
start = time.monotonic()
while True:
    if not select.select([fd], [], [], max(0, 60 - (time.monotonic() - start)))[0]:
        raise TimeoutError('no initial journal snapshot')
    if any(mask == 0x10 for _, mask, _, _ in struct.iter_unpack('iIII', os.read(fd, 65536))):
        break
end = time.monotonic() + 5
count = 0
while select.select([fd], [], [], max(0, end - time.monotonic()))[0]:
    for _, mask, _, _ in struct.iter_unpack('iIII', os.read(fd, 65536)):
        if mask == 0x10:
            continue
        if mask != 0x20:
            raise RuntimeError('unexpected inotify event: ' + str(mask))
        count += 1
print(count)
