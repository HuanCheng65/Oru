"""Check what parity.py does not compare: modes, mtimes, links, quarantine.

Usage: attributes.py <arc-binary> <7zz> <work-dir>

Builds a 7z with an executable script, a private file, a file symlink and
a folder symlink (stored as links), once with folder entries and once
with file entries only, marks the archives as downloaded, extracts them
with arc and compares against the source tree. Every extracted file and
folder, including folders that exist only as parents, must carry the
archive's quarantine. Needs ARC_7Z_LIB in the environment.
"""
import os
import shutil
import subprocess
import sys
import time

ARC, SZ, W = sys.argv[1:4]
QUARANTINE = "com.apple.quarantine"


def sh(*args, cwd=None):
    subprocess.run(args, check=True, cwd=cwd, stdout=subprocess.DEVNULL)


if os.path.exists(W):
    shutil.rmtree(W)
src = os.path.join(W, "src")
os.makedirs(os.path.join(src, "工具/子目录"))
with open(os.path.join(src, "工具/run.sh"), "w") as f:
    f.write("#!/bin/sh\necho hi\n")
os.chmod(os.path.join(src, "工具/run.sh"), 0o755)
with open(os.path.join(src, "工具/子目录/数据.txt"), "w") as f:
    f.write("data")
os.chmod(os.path.join(src, "工具/子目录/数据.txt"), 0o600)
os.symlink("子目录/数据.txt", os.path.join(src, "工具/指向文件"))
os.symlink("子目录", os.path.join(src, "工具/指向目录"))
os.utime(os.path.join(src, "工具/run.sh"), (1577950245, 1577950245))
os.utime(os.path.join(src, "工具/子目录/数据.txt"), (1577779200, 1577779200))

mark = f"0081;{int(time.time()):x};Safari;"
with_dirs = os.path.join(W, "with-dirs.7z")
files_only = os.path.join(W, "files-only.7z")
sh(SZ, "a", "-bso0", "-bsp0", "-snl", with_dirs, "工具", cwd=src)
sh(SZ, "a", "-bso0", "-bsp0", "-snl", files_only, "工具/run.sh", "工具/子目录/数据.txt", "工具/指向文件", cwd=src)
for a in (with_dirs, files_only):
    sh("xattr", "-w", QUARANTINE, mark, a)


def quarantined(p):
    return subprocess.run(["xattr", "-s", "-p", QUARANTINE, p], capture_output=True).returncode == 0


def check(archive):
    out = archive + ".out"
    os.makedirs(out)
    p = subprocess.run([ARC, "x", archive, out], capture_output=True, text=True)
    assert p.returncode == 0, p.stdout[-300:]
    failures = []
    for dirpath, dirnames, filenames in os.walk(out):
        for n in dirnames + filenames:
            got = os.path.join(dirpath, n)
            rel = os.path.relpath(got, out)
            want = os.path.join(src, rel)
            if os.path.islink(want):
                if not os.path.islink(got) or os.readlink(got) != os.readlink(want):
                    failures.append(f"{rel}: link")
                # The link itself is not marked; its target is.
                continue
            sw, sg = os.lstat(want), os.lstat(got)
            if sw.st_mode & 0o7777 != sg.st_mode & 0o7777:
                failures.append(f"{rel}: mode {oct(sw.st_mode & 0o7777)} -> {oct(sg.st_mode & 0o7777)}")
            if os.path.isfile(want) and int(sw.st_mtime) != int(sg.st_mtime):
                failures.append(f"{rel}: mtime {int(sw.st_mtime)} -> {int(sg.st_mtime)}")
            if not quarantined(got):
                failures.append(f"{rel}: no quarantine")
    name = os.path.basename(archive)
    print(f"{'PASS' if not failures else 'FAIL'} {name}" + "".join(f"\n  {f}" for f in failures))
    return not failures


ok = [check(with_dirs), check(files_only)]
print(f"\n{sum(ok)} of {len(ok)} passed")
