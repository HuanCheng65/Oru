"""Round trip of 7z writing: arc c --7z, then arc x, against the source.

Usage: roundtrip.py <arc-binary> <7zz> <work-dir>

Every archive is also tested by the official 7zz as an independent reader.
Compares content, permission bits, mtimes and symlink targets. Mtimes
compare in whole seconds: the archive keeps 100 ns, but extraction sets
whole seconds (for every format). Needs ARC_7Z_LIB in the environment.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys

ARC, SZ, W = sys.argv[1:4]
results = []


def arc(*args):
    p = subprocess.run([ARC, *args], capture_output=True, text=True)
    last = p.stdout.strip().splitlines()[-1] if p.stdout.strip() else ""
    return p.returncode, last


def sz_ok(path, pw=None):
    args = [SZ, "t", "-bso0", "-bsp0", "-p" + (pw or ""), path]
    return subprocess.run(args, capture_output=True).returncode == 0


def tree(root):
    out = {}
    for dirpath, dirnames, filenames in os.walk(root):
        for n in dirnames + filenames:
            p = os.path.join(dirpath, n)
            rel = os.path.relpath(p, root)
            st = os.lstat(p)
            if os.path.islink(p):
                out[rel] = ("l", os.readlink(p))
            elif os.path.isdir(p):
                out[rel] = ("d", oct(st.st_mode & 0o777))
            else:
                digest = hashlib.sha256(open(p, "rb").read()).hexdigest()[:16]
                out[rel] = ("f", digest, oct(st.st_mode & 0o777), st.st_mtime_ns // 1_000_000_000)
    return out


def check(name, ok, detail=""):
    results.append(ok)
    print(f"{'PASS' if ok else 'FAIL'} {name}" + (f"\n  {detail}" if detail and not ok else ""))


if os.path.exists(W):
    shutil.rmtree(W)
src = os.path.join(W, "src", "资料")
os.makedirs(os.path.join(src, "子目录"))
with open(os.path.join(src, "说明.txt"), "w") as f:
    f.write("中文内容\n" * 500)
with open(os.path.join(src, "run.sh"), "w") as f:
    f.write("#!/bin/sh\necho hi\n")
os.chmod(os.path.join(src, "run.sh"), 0o755)
# Seeded, so the archive has the same size every run (exact-volumes needs it).
import random
with open(os.path.join(src, "子目录", "随机.bin"), "wb") as f:
    f.write(random.Random(42).randbytes(300_000))
os.chmod(os.path.join(src, "子目录", "随机.bin"), 0o600)
os.symlink("子目录/随机.bin", os.path.join(src, "指向文件"))
os.symlink("子目录", os.path.join(src, "指向目录"))
os.utime(os.path.join(src, "说明.txt"), ns=(1577950245_123456700, 1577950245_123456700))
want = tree(os.path.join(W, "src"))


def roundtrip(label, extra, pw=None, entry=None):
    out = os.path.join(W, label)
    os.makedirs(out)
    archive = os.path.join(out, "资料.7z")
    rc, last = arc("c", archive, src, "--7z", *extra)
    if rc != 0:
        check(label, False, last)
        return None
    written = sorted(n for n in os.listdir(out))
    first = os.path.join(out, entry or "资料.7z")
    dest = os.path.join(W, label + "-x")
    os.makedirs(dest)
    rc, last = arc("x", first, dest, *([pw] if pw else []))
    got = tree(dest)
    ok = rc == 0 and got == want and sz_ok(first, pw)
    check(f"{label}: {len(written)} file(s)", ok, f"rc={rc} {last}\n  want={want}\n  got={got}")
    return out


roundtrip("plain", [])
roundtrip("password", ["--pw", "密码1234"], pw="密码1234")

out = roundtrip("encrypted-names", ["--pw", "pw", "--encrypt-names"], pw="pw")
if out:
    rc, last = arc("info", os.path.join(out, "资料.7z"))
    check("encrypted-names: info without password", rc != 0 and '"need_password"' in last, last)
    check("encrypted-names: 7zz cannot list without password",
          subprocess.run([SZ, "l", "-p", os.path.join(out, "资料.7z")], capture_output=True).returncode != 0)

size = os.path.getsize(os.path.join(W, "plain", "资料.7z"))
out = roundtrip("tiny-volumes", ["--volume", "40000"], entry="资料.7z.001")
if out:
    vols = sorted(os.listdir(out))
    check(f"tiny-volumes: {len(vols)} volumes of at most 40000 bytes",
          len(vols) > 2 and all(os.path.getsize(os.path.join(out, v)) <= 40000 for v in vols), str(vols))

# Volume size that divides the archive exactly: no empty trailing volume.
divisor = next((d for d in range(2, 5000) if size % d == 0), None)
if divisor is None:
    check(f"exact-volumes: {size} bytes needs a divisor below 5000; change the seed", False)
else:
    out = roundtrip("exact-volumes", ["--volume", str(size // divisor)], entry="资料.7z.001")
    if out:
        check(f"exact-volumes: {divisor} volumes for {size} bytes", len(os.listdir(out)) == divisor, str(os.listdir(out)))

out = roundtrip("one-volume", ["--volume", str(size * 10)])
if out:
    check("one-volume: plain name, no .001", os.listdir(out) == ["资料.7z"], str(os.listdir(out)))

missing = os.path.join(W, "missing")
shutil.copytree(os.path.join(W, "tiny-volumes"), missing)
os.remove(os.path.join(missing, "资料.7z.002"))
dest = os.path.join(W, "missing-x")
os.makedirs(dest)
rc, last = arc("x", os.path.join(missing, "资料.7z.001"), dest)
check("missing volume: reported, nothing extracted",
      rc != 0 and '"missing_volume"' in last and os.listdir(dest) == [], last)

clash = os.path.join(W, "clash")
os.makedirs(clash)
with open(os.path.join(clash, "资料.7z.001"), "wb") as f:
    f.write(b"keep")
rc, last = arc("c", os.path.join(clash, "资料.7z"), src, "--7z", "--volume", "40000")
check("existing .001: refused, left untouched, nothing else written",
      rc != 0 and open(os.path.join(clash, "资料.7z.001"), "rb").read() == b"keep"
      and os.listdir(clash) == ["资料.7z.001"], f"{last} {os.listdir(clash)}")

rc, last = arc("c", os.path.join(W, "bad.zip"), src, "--encrypt-names")
check("ZIP with encrypted names: refused", rc != 0 and "invalid compress request" in last, last)

# Cancel halfway: nothing may be left, single file or volumes.
big = os.path.join(W, "big-src")
os.makedirs(big)
with open(os.path.join(big, "随机.bin"), "wb") as f:
    f.write(os.urandom(30_000_000))
for label, extra in (("cancel", []), ("cancel-volumes", ["--volume", "2000000"])):
    out = os.path.join(W, label)
    os.makedirs(out)
    rc, last = arc("c", os.path.join(out, "大.7z"), big, "--7z", "--cancel-midway", *extra)
    check(f"{label}: cancelled, nothing left", rc != 0 and '"cancelled"' in last and os.listdir(out) == [],
          f"{last} {os.listdir(out)}")

# An unreadable source fails naming the file, and leaves nothing.
locked = os.path.join(W, "locked-src")
os.makedirs(locked)
with open(os.path.join(locked, "可读.txt"), "w") as f:
    f.write("hi")
with open(os.path.join(locked, "不可读.txt"), "w") as f:
    f.write("secret")
os.chmod(os.path.join(locked, "不可读.txt"), 0)
for label, extra in (("unreadable", []), ("unreadable-volumes", ["--volume", "100"])):
    out = os.path.join(W, label)
    os.makedirs(out)
    rc, last = arc("c", os.path.join(out, "a.7z"), locked, "--7z", *extra)
    check(f"{label}: fails naming the file, nothing left",
          rc != 0 and "不可读.txt" in last and os.listdir(out) == [], f"{last} {os.listdir(out)}")
os.chmod(os.path.join(locked, "不可读.txt"), 0o644)

# What another reader sees: the official 7zz's own archive of the same tree
# must list the same sizes, mtimes (to 100 ns) and attribute bits.
def listing(path):
    out = subprocess.run([SZ, "l", "-slt", path], capture_output=True, text=True).stdout
    body = out.split("\n----------\n", 1)[1]
    entries = {}
    for block in body.strip().split("\n\n"):
        kv = dict(l.split(" = ", 1) for l in block.splitlines() if " = " in l)
        entries[kv["Path"]] = (kv.get("Size"), kv.get("Modified"), kv.get("Attributes"))
    return entries
ref = os.path.join(W, "ref.7z")
subprocess.run([SZ, "a", "-bso0", "-bsp0", "-snl", ref, "资料"], cwd=os.path.join(W, "src"), check=True)
ours = listing(os.path.join(W, "plain", "资料.7z"))
theirs = listing(ref)
check("listing matches 7zz's own archive", ours == theirs,
      "\n  ".join(f"{k}: ours={ours.get(k)} 7zz={theirs.get(k)}" for k in sorted(set(ours) | set(theirs)) if ours.get(k) != theirs.get(k)))

# Hundreds of volumes under the default open-file limit of 256.
import resource
out = os.path.join(W, "many")
os.makedirs(out)
p = subprocess.run([ARC, "c", os.path.join(out, "资料.7z"), src, "--7z", "--volume", "1000"], capture_output=True, text=True,
                   preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (256, 256)))
count = len(os.listdir(out))
check(f"{count} volumes written under a 256 open-file limit", p.returncode == 0 and count > 256, p.stdout[-200:])

print(f"\n{sum(results)} of {len(results)} passed")
