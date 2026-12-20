#!/usr/bin/env python3
"""Tiny FUSE filesystem: getattr on /stall sleeps for 60 s.

Used by cli/portal-impl when fusepy is available. The root directory
answers immediately so the mount is usable; the helper blocks when it
stats the stalled entry.
"""

import errno
import os
import signal
import stat
import sys
import time

try:
    from fuse import FUSE, FuseOSError, Operations
except ImportError:
    sys.stderr.write("fusepy is not installed\n")
    sys.exit(2)


class StallFS(Operations):
    def getattr(self, path, fh=None):
        if path == "/stall" or path.startswith("/stall/"):
            time.sleep(60)
        if path == "/":
            return {
                "st_mode": stat.S_IFDIR | 0o755,
                "st_nlink": 2,
                "st_size": 0,
            }
        raise FuseOSError(errno.ENOENT)

    def readdir(self, path, fh):
        if path == "/":
            return [".", "..", "stall"]
        raise FuseOSError(errno.ENOENT)

    def access(self, path, mode):
        return 0

    def statfs(self, path):
        return {
            "f_bsize": 4096,
            "f_frsize": 4096,
            "f_blocks": 1,
            "f_bfree": 1,
            "f_bavail": 1,
            "f_files": 1,
            "f_ffree": 1,
            "f_favail": 1,
            "f_namemax": 255,
        }


def main():
    if len(sys.argv) != 2:
        sys.stderr.write("usage: fuse_stall.py <mountpoint>\n")
        return 2
    mountpoint = sys.argv[1]
    os.makedirs(mountpoint, exist_ok=True)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    FUSE(StallFS(), mountpoint, foreground=True, nothreads=True, allow_other=False)
    return 0


if __name__ == "__main__":
    sys.exit(main())
