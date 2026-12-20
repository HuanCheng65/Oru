"""Record what arccore does with every archive it routes to 7-Zip.

Usage: parity.py <arc-binary> <corpus-fmt-dir> <work-dir> <out.jsonl>

Runs `arc info` and `arc x` per case and writes one JSON line per case:
the entry list from info (or the error kind), and a manifest of the
extracted tree (or the error kind). Run once per backend and diff the
two files; the case list carries no format hint, so detection is part
of what is compared.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys

ARC, C, W, OUT = sys.argv[1:5]


def sh(*args):
    subprocess.run(args, check=True)


def prepare():
    """Derived fixtures: truncations, missing volumes, single streams."""
    if os.path.exists(W):
        shutil.rmtree(W)
    d = os.path.join(W, "fx")
    os.makedirs(d)

    def cut(src, dst, num, den):
        data = open(src, "rb").read()
        open(os.path.join(d, dst), "wb").write(data[: len(data) * num // den])

    cut(f"{C}/solid.7z", "solid_half.7z", 1, 2)
    cut(f"{C}/rar/test_read_format_rar5_solid.rar", "rar5_2of3.rar", 2, 3)

    def volumes(dst, srcs):
        sub = os.path.join(d, dst)
        os.makedirs(sub)
        for s in srcs:
            shutil.copy(s, sub)
        return sub

    r = f"{C}/rar"
    volumes("miss_split7z", [f"{C}/split.7z.001"])
    volumes("miss_rar4", [f"{r}/test_read_format_rar_multivolume.part000{i}.rar" for i in (1, 2, 4)])
    volumes("miss_rar5", [f"{r}/test_read_format_rar5_multiarchive.part0{i}.rar" for i in (1, 2, 3, 4, 6, 7, 8)])
    volumes("miss_spanned", [f"{C}/spanned.zip"])

    text = os.path.join(d, "plain.txt")
    with open(text, "w") as f:
        f.write("单个压缩流 single stream\n" * 2000)
    # gzip records the source's mtime; pin it so runs compare equal.
    os.utime(text, (1700000000, 1700000000))
    for tool, ext in (("gzip", "gz"), ("xz", "xz"), ("bzip2", "bz2"), ("zstd", "zst")):
        out = os.path.join(d, f"plain.txt.{ext}")
        with open(out, "wb") as f:
            subprocess.run([tool, "-c", text], check=True, stdout=f, stderr=subprocess.DEVNULL)
    os.remove(text)
    return d


def cases(fx):
    r = f"{C}/rar"
    rar_entries = sorted(
        n for n in os.listdir(r)
        if not any(n.endswith(f".part{p}.rar") for p in
                   ["0002", "0003", "0004"] + [f"0{i}" for i in range(2, 9)])
    )
    out = []
    for n in rar_entries:
        pw = "password" if "encrypted" in n else None
        out.append((f"rar/{n}", f"{r}/{n}", pw))
    out += [
        ("7z/solid", f"{C}/solid.7z", None),
        ("7z/bcj2", f"{C}/bcj2.7z", None),
        ("7z/enc_data", f"{C}/enc_data.7z", "Secret1"),
        ("7z/enc_header", f"{C}/enc_header.7z", "Secret1"),
        ("split/7z", f"{C}/split.7z.001", None),
        ("split/zip", f"{C}/split.zip.001", None),
        ("zip/spanned", f"{C}/spanned.zip", None),
        ("tar/lz4", f"{C}/t.tar.lz4", None),
        ("pw/7z_header_none", f"{C}/enc_header.7z", None),
        ("pw/7z_header_wrong", f"{C}/enc_header.7z", "nope"),
        ("pw/7z_data_none", f"{C}/enc_data.7z", None),
        ("pw/7z_data_wrong", f"{C}/enc_data.7z", "nope"),
        ("pw/rar5_data_none", f"{r}/test_read_format_rar5_encrypted.rar", None),
        ("pw/rar5_data_wrong", f"{r}/test_read_format_rar5_encrypted.rar", "nope"),
        ("pw/rar4_names_none", f"{r}/test_read_format_rar4_encrypted_filenames.rar", None),
        ("pw/rar4_names_wrong", f"{r}/test_read_format_rar4_encrypted_filenames.rar", "nope"),
        ("pw/rar5_names_wrong", f"{r}/test_read_format_rar5_encrypted_filenames.rar", "nope"),
        ("trunc/7z_half", f"{fx}/solid_half.7z", None),
        ("trunc/rar5_2of3", f"{fx}/rar5_2of3.rar", None),
        ("missing/split7z", f"{fx}/miss_split7z/split.7z.001", None),
        ("missing/rar4", f"{fx}/miss_rar4/test_read_format_rar_multivolume.part0001.rar", None),
        ("missing/rar5", f"{fx}/miss_rar5/test_read_format_rar5_multiarchive.part01.rar", None),
        ("missing/spanned", f"{fx}/miss_spanned/spanned.zip", None),
    ]
    for ext in ("gz", "xz", "bz2", "zst"):
        out.append((f"stream/{ext}", f"{fx}/plain.txt.{ext}", None))
    return out


def run(args):
    p = subprocess.run([ARC] + args, capture_output=True, text=True)
    last = p.stdout.strip().splitlines()[-1] if p.stdout.strip() else ""
    if p.returncode != 0:
        if last.startswith("ERROR "):
            return None, json.loads(last[6:])
        return None, {"crash": p.returncode, "stderr": p.stderr[-300:]}
    return p.stdout, None


def info(path, pw):
    out, err = run(["info", path] + ([pw] if pw else []))
    if err:
        return {"error": err}
    j = json.loads(out)
    return {
        "format": j["format"],
        "needs_password": j["needs_password"],
        "total_size": j["total_size"],
        "entries": sorted(
            [e["path"], e["is_dir"], e["size"], e["packed_size"], e["mtime"], e["encrypted"]]
            for e in j["entries"]
        ),
    }


def manifest(root):
    rows = []
    for dirpath, dirnames, filenames in os.walk(root):
        for n in sorted(dirnames + filenames):
            full = os.path.join(dirpath, n)
            rel = os.path.relpath(full, root)
            if os.path.islink(full):
                rows.append([rel, "l", os.readlink(full)])
            elif os.path.isdir(full):
                rows.append([rel, "d", ""])
            else:
                rows.append([rel, "f", hashlib.sha256(open(full, "rb").read()).hexdigest()[:16]])
    return sorted(rows)


def extract(path, pw, dest):
    os.makedirs(dest)
    _, err = run(["x", path, dest] + ([pw] if pw else []))
    if err:
        return {"error": err, "left": manifest(dest)}
    return {"tree": manifest(dest)}


fx = prepare()
with open(OUT, "w") as f:
    for i, (name, path, pw) in enumerate(cases(fx)):
        row = {"case": name, "info": info(path, pw), "x": extract(path, pw, os.path.join(W, f"x{i}"))}
        f.write(json.dumps(row, ensure_ascii=False, sort_keys=True) + "\n")
        state = "err" if "error" in row["x"] else f"{len(row['x']['tree'])} items"
        print(f"{name:32} info={'err' if 'error' in row['info'] else 'ok':3} x={state}")
