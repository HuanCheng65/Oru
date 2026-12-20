#!/usr/bin/env python3
"""Performance benchmark across engines.

Usage: bench.py <corpus_dir> <official_7zz> [filter]
Each case runs 3 times (after one warm-up); the median wall time is reported.
Output dirs are removed between runs, outside the timed region.
A non-zero exit from any timed command aborts the benchmark.
"""
import os
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
LA = HERE / "build/la_probe"
RS = HERE / "probes/rs_probe/target/release/rs_probe"
BSDTAR = "/opt/homebrew/opt/libarchive/bin/bsdtar"
# The app's engine (core/examples/arc.rs); needs ARC_7Z_LIB in the environment.
ARC = HERE.parent.parent / "core/target/release/examples/arc"

corpus, SZ = Path(sys.argv[1]), sys.argv[2]
flt = sys.argv[3] if len(sys.argv) > 3 else ""
P = corpus / "perf"
SRC = corpus / "_src/perf_src"
OUT = corpus / "_out"


def timed(cmd, cwd=None):
    t = time.perf_counter()
    r = subprocess.run(cmd, cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    dt = time.perf_counter() - t
    if r.returncode != 0:
        raise SystemExit(f"FAILED ({r.returncode}): {' '.join(map(str, cmd))}\n"
                         f"{r.stderr.decode(errors='replace')[:500]}")
    return dt


def clean():
    if OUT.exists():
        shutil.rmtree(OUT)
    OUT.mkdir()


def case(group, label, cmd, cwd=None, needs_clean=False, size_of=None):
    if flt and flt not in f"{group} {label}":
        return
    times = []
    for i in range(4):
        if needs_clean:
            clean()
        dt = timed(cmd, cwd)
        if i:
            times.append(dt)
    size = f"\t{Path(size_of).stat().st_size}" if size_of else ""
    print(f"{group}\t{label}\t{statistics.median(times):.3f}{size}", flush=True)


def main():
    ncpu = os.cpu_count()
    # ------------------------------------------------ list (open + enumerate)
    for name in ("small", "big"):
        z, s7 = P / f"{name}.zip", P / f"{name}.7z"
        case(f"list {name}.zip", "libarchive", [LA, "names", z])
        case(f"list {name}.zip", "7zz", [SZ, "l", z])
        case(f"list {name}.zip", "xad", ["lsar", z])
        case(f"list {name}.zip", "rust-zip", [RS, "zip-list", z])
        case(f"list {name}.7z", "libarchive", [LA, "names", s7])
        case(f"list {name}.7z", "7zz", [SZ, "l", s7])
        case(f"list {name}.7z", "xad", ["lsar", s7])

    # ------------------------------------------------ decode all into a sink
    for name in ("small", "big"):
        for ext in ("zip", "7z", "tar.gz", "tar.zst"):
            a = P / f"{name}.{ext}"
            g = f"decode {name}.{ext}"
            case(g, "libarchive", [LA, "null", a])
            case(g, "7zz(t,mt)", [SZ, "t", a])
            case(g, "7zz(t,1thr)", [SZ, "t", "-mmt=1", a])
            if ext == "zip":
                case(g, "rust-zip(1thr)", [RS, "zip-null", a, "1"])
                case(g, f"rust-zip({ncpu}thr)", [RS, "zip-null", a, str(ncpu)])
            if ext == "7z":
                case(g, "rust-7z", [RS, "7z-null", a])

    # ------------------------------------------------ extract to APFS
    for name in ("small", "big"):
        z = P / f"{name}.zip"
        g = f"extract {name}.zip"
        case(g, "ditto", ["ditto", "-x", "-k", z, OUT / "x"], needs_clean=True)
        case(g, "bsdtar(libarchive)", [BSDTAR, "-xf", z, "-C", OUT], needs_clean=True)
        case(g, "7zz", [SZ, "x", "-y", f"-o{OUT}", z], needs_clean=True)
        case(g, "unar(xad)", ["unar", "-q", "-o", OUT, z], needs_clean=True)
        case(g, f"rust-zip(par)", [RS, "zip-x", z, OUT], needs_clean=True)
        case(g, "arccore(app engine)", [ARC, "x", z, OUT], needs_clean=True)
        for ext in ("7z", "tar.zst"):
            a = P / f"{name}.{ext}"
            g = f"extract {name}.{ext}"
            case(g, "bsdtar(libarchive)", [BSDTAR, "-xf", a, "-C", OUT], needs_clean=True)
            if ext == "tar.zst":
                # 7zz unpacks one layer at a time: zst -> tar, then tar -> files.
                case(g, "7zz(pipe)", ["sh", "-c", f'"{SZ}" x -so "{a}" | "{SZ}" x -si -ttar -y "-o{OUT}"'],
                     needs_clean=True)
                # XADMaster has no zstd support (see matrix), so no unar case.
            else:
                case(g, "7zz", [SZ, "x", "-y", f"-o{OUT}", a], needs_clean=True)
                case(g, "unar(xad)", ["unar", "-q", "-o", OUT, a], needs_clean=True)

    # ------------------------------------------------ pull one entry out
    # Middle entry of the many-small-files set; index found from libarchive.
    z = P / "small.zip"
    names = subprocess.run([LA, "names", z], capture_output=True, check=True,
                           text=True, errors="replace").stdout.splitlines()
    mid = len(names) // 2
    target = bytes.fromhex(names[mid].split("\t")[1][4:]).decode()
    case("one small.zip", "libarchive(scan)", [LA, "one", z, str(mid)])
    case("one small.zip", "rust-zip(seek)", [RS, "zip-one", z, str(mid)])
    case("one small.zip", "7zz", [SZ, "e", "-y", f"-o{OUT}", z, target], needs_clean=True)
    case("one small.zip", "unar(xad)", ["unar", "-q", "-o", OUT, z, target], needs_clean=True)
    s7 = P / "small.7z"
    case("one small.7z", "libarchive(scan)", [LA, "one", s7, str(mid)])
    case("one small.7z", "7zz", [SZ, "e", "-y", f"-o{OUT}", s7, target], needs_clean=True)

    # ------------------------------------------------ compress
    for name in ("small", "big"):
        src = SRC / name
        g = f"compress {name} -> zip"
        case(g, "ditto", ["ditto", "-c", "-k", "--sequesterRsrc", ".", OUT / "a.zip"],
             cwd=src, needs_clean=True, size_of=OUT / "a.zip")
        case(g, "zip(Info-ZIP)", ["zip", "-q", "-r", OUT / "a.zip", "."], cwd=src, needs_clean=True, size_of=OUT / "a.zip")
        case(g, "bsdtar(libarchive)", [BSDTAR, "-a", "-cf", OUT / "a.zip", "."], cwd=src,
             needs_clean=True, size_of=OUT / "a.zip")
        case(g, "7zz(mt)", [SZ, "a", "-tzip", "-mx=5", OUT / "a.zip", "."], cwd=src,
             needs_clean=True, size_of=OUT / "a.zip")
        case(g, "arccore(app engine)", [ARC, "c", OUT / "a.zip", src], needs_clean=True,
             size_of=OUT / "a.zip")
        g = f"compress {name} -> 7z"
        case(g, "7zz(mt)", [SZ, "a", "-t7z", "-mx=5", OUT / "a.7z", "."], cwd=src,
             needs_clean=True, size_of=OUT / "a.7z")
        case(g, "bsdtar(libarchive)", [BSDTAR, "--format", "7zip", "-cf", OUT / "a.7z", "."],
             cwd=src, needs_clean=True, size_of=OUT / "a.7z")
    clean()


if __name__ == "__main__":
    main()
