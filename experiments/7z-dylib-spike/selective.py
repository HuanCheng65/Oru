"""Check selective extraction against full extraction.

Usage: selective.py <arc-binary> <corpus-fmt-dir> <demo-out-dir> <work-dir>

For each case, the entries chosen (and the folder prefix stripped, as the
app does when extracting a subfolder) must come out exactly as the same
files do in a full extraction. Needs ARC_7Z_LIB in the environment.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys

ARC, C, DEMO, W = sys.argv[1:5]


def run(args):
    p = subprocess.run([ARC] + args, capture_output=True, text=True)
    last = p.stdout.strip().splitlines()[-1] if p.stdout.strip() else ""
    return p.returncode, last


def tree(root):
    out = {}
    for dirpath, dirnames, filenames in os.walk(root):
        for n in dirnames + filenames:
            full = os.path.join(dirpath, n)
            rel = os.path.relpath(full, root)
            if os.path.islink(full):
                out[rel] = "l:" + os.readlink(full)
            elif os.path.isdir(full):
                out[rel] = "d"
            else:
                out[rel] = hashlib.sha256(open(full, "rb").read()).hexdigest()[:16]
    return out


def entries(path, pw):
    p = subprocess.run([ARC, "info", path] + ([pw] if pw else []), capture_output=True, text=True)
    assert p.returncode == 0, p.stdout[-300:]
    return json.loads(p.stdout)["entries"]


def check(name, path, pw, pick, prefix=""):
    """`pick` selects entries from the list; `prefix` is stripped from them."""
    es = entries(path, pw)
    chosen = [e for e in es if pick(e)]
    assert chosen, f"{name}: nothing picked"
    full = os.path.join(W, name.replace("/", "_") + "-full")
    part = os.path.join(W, name.replace("/", "_") + "-part")
    os.makedirs(full)
    os.makedirs(part)
    rc, last = run(["x", path, full] + ([pw] if pw else []))
    assert rc == 0, f"{name}: full extraction failed: {last}"
    idx = ",".join(str(e["index"]) for e in chosen)
    rc, last = run(["xs", path, part, prefix, idx] + ([pw] if pw else []))
    got = tree(part)
    want = {}
    picked = {e["path"] for e in chosen}
    for rel, v in tree(full).items():
        inner = rel
        if prefix:
            if not rel.startswith(prefix + "/"):
                continue
            inner = rel[len(prefix) + 1:]
        if rel in picked:
            want[inner] = v
    # Folders the chosen files live in are created too.
    for rel in list(want):
        d = os.path.dirname(rel)
        while d:
            want.setdefault(d, "d")
            d = os.path.dirname(d)
    ok = rc == 0 and got == want
    print(f"{'PASS' if ok else 'FAIL'} {name}: {len(chosen)} of {len(es)} entries" + ("" if ok else f"\n  rc={rc} {last}\n  want={want}\n  got={got}"))
    return ok


if os.path.exists(W):
    shutil.rmtree(W)
os.makedirs(W)
r = f"{C}/rar"
files = lambda e: not e["is_dir"]
results = [
    # The last file of a solid block: everything before it is decoded and skipped.
    check("7z/solid-last", f"{C}/solid.7z", None, lambda e: e["path"] == "hello.txt"),
    check("7z/solid-middle", f"{C}/solid.7z", None, lambda e: e["path"] == "dir/中文名.txt"),
    check("rar5/solid-last", f"{r}/test_read_format_rar5_solid.rar", None,
          lambda e: files(e) and e["index"] == max(x["index"] for x in entries(f"{r}/test_read_format_rar5_solid.rar", None) if not x["is_dir"])),
    check("rar5/multi-solid-one", f"{r}/test_read_format_rar5_multiple_files_solid.rar", None,
          lambda e: files(e) and e["index"] == 2),
    check("rar4/encrypted-one", f"{r}/test_read_format_rar4_solid_encrypted.rar", "password",
          lambda e: files(e) and e["index"] == 2),
    # A subfolder, extracted with its prefix stripped, as the app does.
    check("7z/demo-subfolder", f"{DEMO}/资料备份.7z", "1234",
          lambda e: e["path"].startswith("参考论文/") and not e["is_dir"], prefix="参考论文"),
    # A hard link alone: its target is not requested, so it cannot be linked.
    check("rar5/hardlink-alone", f"{r}/test_read_format_rar5_hardlink.rar", None,
          lambda e: e["path"] == "hardlink.txt"),
    check("rar5/symlink-alone", f"{r}/test_read_format_rar5_symlink.rar", None,
          lambda e: e["path"] == "symlink.txt"),
    check("split/7z-one", f"{C}/split.7z.001", None, lambda e: e["path"] == "hello.txt"),
]
print(f"\n{sum(results)} of {len(results)} passed")
