#!/usr/bin/env python3
"""Build the engine-evaluation corpus.

Usage: gen_corpus.py <corpus_dir> <libarchive_test_dir>

Three groups:
  enc/    ZIPs whose entry names are stored in legacy code pages, written by a
          minimal ZIP writer so that the name bytes, the UTF-8 flag (bit 11)
          and the Info-ZIP Unicode Path extra field (0x7075) are exactly
          controlled.
  fmt/    One archive per format feature (Zip64, ZipCrypto, AES, Deflate64,
          solid/encrypted 7z, split volumes, tar.*, RAR fixtures).
  perf/   Many-small-files and single-large-file sets, plus archives of them.

Every external tool call is checked; any failure aborts the run.
"""
import os
import shutil
import struct
import subprocess
import sys
import zlib
from pathlib import Path

SDK = Path("/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/"
           "Developer/SDKs/MacOSX.sdk")


def run(*args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True, stdout=subprocess.DEVNULL)


# ---------------------------------------------------------------- minimal ZIP

def write_zip(path, entries):
    """entries: list of dict(name=bytes, data=bytes, flags=int, extra=bytes).

    Deflate-compressed, no data descriptor, version 2.0. Only what the encoding
    tests need; not a general writer.
    """
    out = bytearray()
    central = bytearray()
    for e in entries:
        name, data = e["name"], e["data"]
        flags, extra = e.get("flags", 0), e.get("extra", b"")
        comp = zlib.compressobj(6, zlib.DEFLATED, -15)
        cdata = comp.compress(data) + comp.flush()
        crc = zlib.crc32(data)
        offset = len(out)
        out += struct.pack("<IHHHHHIIIHH", 0x04034B50, 20, flags, 8, 0, 0x21,
                           crc, len(cdata), len(data), len(name), len(extra))
        out += name + extra + cdata
        central += struct.pack("<IHHHHHHIIIHHHHHII", 0x02014B50, 0x0014, 20,
                               flags, 8, 0, 0x21, crc, len(cdata), len(data),
                               len(name), len(extra), 0, 0, 0, 0, offset)
        central += name + extra
    cd_off = len(out)
    out += central
    out += struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, len(entries), len(entries),
                       len(central), cd_off, 0)
    Path(path).write_bytes(out)


def unicode_path_extra(legacy_name: bytes, utf8_name: bytes) -> bytes:
    body = struct.pack("<BI", 1, zlib.crc32(legacy_name)) + utf8_name
    return struct.pack("<HH", 0x7075, len(body)) + body


ENC_NAMES = {
    # code page -> list of (logical) names, as typical Windows users write them
    "gbk": ["新建文件夹/", "新建文件夹/报告_最终版.docx", "照片/2024年春节合影.jpg",
            "照片/", "说明.txt"],
    "big5": ["資料夾/", "資料夾/簡報_定稿.pptx", "說明文件.txt"],
    "shift_jis": ["フォルダ/", "フォルダ/資料_最終版.xlsx", "説明書.txt"],
    "cp437": ["Café/", "Café/Résumé.txt", "naïve.txt"],
    "cp866": ["Документы/", "Документы/Отчёт.docx"],
}


def build_enc(d: Path):
    d.mkdir(parents=True, exist_ok=True)
    expected = []

    def ents(names, codec, flags=0, with_7075=False):
        res = []
        for n in names:
            raw = n.encode(codec)
            extra = unicode_path_extra(raw, n.encode()) if with_7075 else b""
            data = b"" if n.endswith("/") else (n * 20).encode()
            res.append(dict(name=raw, data=data, flags=flags, extra=extra))
        return res

    for cp, names in ENC_NAMES.items():
        f = d / f"{cp}_noflag.zip"
        write_zip(f, ents(names, cp))
        expected.append((f.name, cp, names))

    # Correct modern archive: UTF-8 bytes with bit 11 set.
    names = ENC_NAMES["gbk"]
    write_zip(d / "utf8_flag.zip", ents(names, "utf-8", flags=0x800))
    expected.append(("utf8_flag.zip", "utf-8", names))
    # UTF-8 bytes without bit 11 (what Info-ZIP/ditto on macOS often produce).
    write_zip(d / "utf8_noflag.zip", ents(names, "utf-8"))
    expected.append(("utf8_noflag.zip", "utf-8", names))
    # GBK legacy name + 0x7075 Unicode Path extra (WinRAR / 7-Zip -mcu style).
    write_zip(d / "gbk_with_7075.zip", ents(names, "gbk", with_7075=True))
    expected.append(("gbk_with_7075.zip", "gbk+7075", names))
    # Single short name: too few bytes for a statistical detector.
    short = ["报告.txt"]
    write_zip(d / "gbk_short.zip", ents(short, "gbk"))
    expected.append(("gbk_short.zip", "gbk", short))

    with open(d / "EXPECTED.tsv", "w") as fh:
        for fn, cp, names in expected:
            fh.write(f"{fn}\t{cp}\t{'|'.join(names)}\n")


# ---------------------------------------------------------------- formats

def build_fmt(d: Path, la_test: Path, scratch: Path):
    d.mkdir(parents=True, exist_ok=True)
    src = scratch / "fmt_src"
    if src.exists():
        shutil.rmtree(src)
    (src / "dir").mkdir(parents=True)
    (src / "hello.txt").write_text("hello world\n" * 1000)
    (src / "dir" / "中文名.txt").write_text("内容\n" * 1000)
    (src / "dir" / "rand.bin").write_bytes(os.urandom(300_000))

    z = ["7zz", "a", "-bd", "-bso0", "-bsp0"]
    run(*z, "-tzip", str(d / "deflate.zip"), ".", cwd=src)
    run(*z, "-tzip", "-mm=Deflate64", str(d / "deflate64.zip"), ".", cwd=src)
    run(*z, "-tzip", "-mm=BZip2", str(d / "bzip2.zip"), ".", cwd=src)
    run(*z, "-tzip", "-mm=LZMA", str(d / "lzma.zip"), ".", cwd=src)
    run(*z, "-tzip", "-mm=PPMd", str(d / "ppmd.zip"), ".", cwd=src)
    run(*z, "-tzip", "-pSecret1", "-mem=ZipCrypto", str(d / "zipcrypto.zip"), ".", cwd=src)
    run(*z, "-tzip", "-pSecret1", "-mem=AES256", str(d / "aes256.zip"), ".", cwd=src)
    run(*z, "-t7z", "-ms=on", str(d / "solid.7z"), ".", cwd=src)
    run(*z, "-t7z", "-pSecret1", str(d / "enc_data.7z"), ".", cwd=src)
    run(*z, "-t7z", "-pSecret1", "-mhe=on", str(d / "enc_header.7z"), ".", cwd=src)
    run(*z, "-t7z", "-m0=BCJ2", "-m1=LZMA2", str(d / "bcj2.7z"), ".", cwd=src)
    run(*z, "-t7z", "-v200k", str(d / "split.7z"), ".", cwd=src)
    # Real spanned ZIP (.z01 + .zip) as Windows tools and Info-ZIP make it.
    run("zip", "-q", "-r", "-s", "200k", str(d / "spanned.zip"), ".", cwd=src)
    # 7-Zip style split zip (.zip.001, .zip.002): byte-split of one zip.
    run(*z, "-tzip", "-v200k", str(d / "split.zip"), ".", cwd=src)
    # Zip64: more than 65535 entries.
    many = scratch / "fmt_many"
    if not many.exists():
        many.mkdir()
        for i in range(70_000):
            (many / f"{i:05d}.txt").write_bytes(b"x")
    run(*z, "-tzip", "-mm=Copy", str(d / "zip64_70k.zip"), ".", cwd=many)
    # Apple baseline writer.
    run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(src), str(d / "ditto.zip"))
    for ext, flag in [("tar.gz", "-z"), ("tar.bz2", "-j"), ("tar.xz", "-J"),
                      ("tar.zst", "--zstd"), ("tar.lz4", "--lz4")]:
        run("/opt/homebrew/opt/libarchive/bin/bsdtar", "-c", flag, "-f",
            str(d / f"t.{ext}"), ".", cwd=src)

    # RAR fixtures from libarchive's test suite (we cannot create RAR).
    rar = d / "rar"
    rar.mkdir(exist_ok=True)
    picks = [
        "test_read_format_rar.rar", "test_read_format_rar_unicode.rar",
        "test_read_format_rar_compress_best.rar", "test_read_format_rar_filter.rar",
        "test_read_format_rar4_encrypted.rar", "test_read_format_rar4_encrypted_filenames.rar",
        "test_read_format_rar4_solid_encrypted.rar",
        "test_read_format_rar5_compressed.rar", "test_read_format_rar5_solid.rar",
        "test_read_format_rar5_multiple_files_solid.rar",
        "test_read_format_rar5_symlink.rar", "test_read_format_rar5_hardlink.rar",
        "test_read_format_rar5_blake2.rar", "test_read_format_rar5_arm.rar",
        "test_read_format_rar5_win32.rar",
        "test_read_format_rar5_encrypted.rar",
        "test_read_format_rar5_encrypted_filenames.rar",
    ]
    picks += [p.name[:-3] for p in la_test.glob("test_read_format_rar_multivolume.part*.rar.uu")]
    picks += [p.name[:-3] for p in la_test.glob("test_read_format_rar5_multiarchive.part*.rar.uu")]
    missing = [p for p in picks if not (la_test / f"{p}.uu").exists()]
    if missing:
        raise SystemExit(f"missing RAR fixtures in {la_test}: {missing}")
    for p in picks:
        run("uudecode", "-o", str(rar / p), str(la_test / f"{p}.uu"))


# ---------------------------------------------------------------- perf

def build_perf(d: Path, scratch: Path):
    d.mkdir(parents=True, exist_ok=True)
    small = scratch / "perf_src" / "small"
    if not small.exists():
        # Real-world many-small-files tree: the whole macOS SDK (~32k regular
        # files). Its symlinks point at paths outside the copy, so drop them.
        small.mkdir(parents=True)
        run("rsync", "-a", f"{SDK}/", str(small))
        run("find", str(small), "-type", "l", "-delete")
    big = scratch / "perf_src" / "big"
    if not big.exists():
        # Single ~1 GiB file of realistic mixed binary: concatenated Xcode dylibs.
        big.mkdir(parents=True)
        dylibs = sorted(Path("/Applications/Xcode.app/Contents").rglob("*.dylib"),
                        key=lambda p: -p.stat().st_size)
        target, n = 1 << 30, 0
        with open(big / "big.bin", "wb") as fh:
            for p in dylibs:
                if p.is_symlink():
                    continue
                with open(p, "rb") as src:
                    shutil.copyfileobj(src, fh)
                n += p.stat().st_size
                if n >= target:
                    break
        if n < target:
            raise SystemExit(f"only {n} bytes of dylibs found for big.bin")

    z = ["7zz", "a", "-bd", "-bso0", "-bsp0"]
    for name, src in [("small", small), ("big", big)]:
        run(*z, "-tzip", "-mx=5", str(d / f"{name}.zip"), ".", cwd=src)
        run(*z, "-t7z", "-mx=5", "-ms=on", str(d / f"{name}.7z"), ".", cwd=src)
        run("/opt/homebrew/opt/libarchive/bin/bsdtar", "-c", "--zstd", "-f",
            str(d / f"{name}.tar.zst"), ".", cwd=src)
        run("/opt/homebrew/opt/libarchive/bin/bsdtar", "-c", "-z", "-f",
            str(d / f"{name}.tar.gz"), ".", cwd=src)


def main():
    corpus, la_test = Path(sys.argv[1]), Path(sys.argv[2])
    scratch = corpus / "_src"
    scratch.mkdir(parents=True, exist_ok=True)
    # 7zz "a" appends to an existing archive, so outputs are rebuilt from scratch;
    # the slow-to-copy sources under _src are kept.
    for sub in ("enc", "fmt", "perf"):
        if (corpus / sub).exists():
            shutil.rmtree(corpus / sub)
    build_enc(corpus / "enc")
    build_fmt(corpus / "fmt", la_test, scratch)
    build_perf(corpus / "perf", scratch)


if __name__ == "__main__":
    main()
