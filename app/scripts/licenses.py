"""Writes the third-party license list the About window shows.

Usage: python3 -I licenses.py <repository root> <output .json> <cargo> <Sparkle folder>

Every Rust package the engine ships on either kind of Mac (normal dependencies,
not build tools or macros), the C libraries those packages compile in,
7-Zip and Sparkle. Each entry carries the license text read from the package
itself. A package without a license file, or under a license outside
ALLOWED, stops the build: the list is never incomplete or wrong in silence.
"""
import json, plistlib, re, subprocess, sys
from pathlib import Path

root, out, cargo, sparkle = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], Path(sys.argv[4])

# Licenses the app may ship under. One of an "A OR B" choice is taken in
# this order of preference; "A AND B" needs both.
ALLOWED = ["MIT", "Apache-2.0", "BSD-3-Clause", "BSD-2-Clause", "0BSD", "ISC", "Zlib",
           "MIT-0", "CC0-1.0", "Unicode-3.0", "Apache-2.0 WITH LLVM-exception", "bzip2-1.0.6"]

# C libraries that Rust packages compile into the engine, with their own
# license files inside those packages.
BUNDLED_C = {
    "zstd-sys": ("Zstandard", lambda v, d: v.split("+zstd.")[1], "BSD-3-Clause", ["zstd/LICENSE"]),
    "liblzma-sys": ("XZ Utils (liblzma)", lambda v, d: xz_version(d), "0BSD", ["xz/COPYING.0BSD"]),
}

# Packages published without their license file, and the package from the
# same repository that has it.
LICENSE_IN = {"alloc-stdlib": "alloc-no-stdlib"}

LICENSE_FILES = re.compile(r"^(LICEN[CS]E|COPYING|NOTICE)", re.IGNORECASE)


def xz_version(directory):
    header = (directory / "xz/src/liblzma/api/lzma/version.h").read_text()
    return ".".join(re.search(rf"^#define LZMA_VERSION_{part} (\d+)$", header, re.M).group(1)
                    for part in ("MAJOR", "MINOR", "PATCH"))


def choose(expr):
    """The licenses taken from an SPDX expression (old "A/B" means OR)."""
    expr = expr.replace("/", " OR ").strip()
    if expr.startswith("(") and expr.endswith(")") and expr.count("(") == 1:
        expr = expr[1:-1]
    parts = [p.strip() for p in re.split(r"\s+AND\s+", expr)]
    taken = []
    for part in parts:
        options = [o.strip("() ") for o in re.split(r"\s+OR\s+", part)]
        ok = [o for o in ALLOWED if o in options]
        if not ok:
            raise SystemExit(f"license '{expr}': none of {options} is allowed")
        taken.append(ok[0])
    return taken


def texts(directory, licenses):
    """License text for the chosen licenses, from the package's own files."""
    files = sorted(p for p in directory.iterdir() if p.is_file() and LICENSE_FILES.match(p.name))
    picked = []
    for lic in licenses:
        key = {"Apache-2.0": "APACHE", "Apache-2.0 WITH LLVM-exception": "APACHE"}.get(lic, lic.split("-")[0].upper())
        specific = [p for p in files if key in p.name.upper()]
        picked += specific or [p for p in files if p.stem.upper() in ("LICENSE", "LICENCE", "COPYING")]
    picked = list(dict.fromkeys(picked))
    if not picked:
        raise SystemExit(f"{directory.name}: no license file for {licenses}")
    return "\n\n".join(p.read_text(errors="strict") for p in picked)


meta = json.loads(subprocess.run(
    [cargo, "metadata", "--format-version", "1", "--locked",
     "--filter-platform", "aarch64-apple-darwin", "--filter-platform", "x86_64-apple-darwin",
     "--manifest-path", str(root / "core/Cargo.toml")],
    stdout=subprocess.PIPE, text=True, check=True).stdout)
packages = {p["id"]: p for p in meta["packages"]}
nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}
engine = next(p["id"] for p in meta["packages"] if p["id"] in meta["workspace_members"])

shipped, stack = set(), [engine]
while stack:
    for dep in nodes[stack.pop()]["deps"]:
        normal = any(k["kind"] is None for k in dep["dep_kinds"])
        macro = any("proc-macro" in t["kind"] for t in packages[dep["pkg"]]["targets"])
        if normal and not macro and dep["pkg"] not in shipped:
            shipped.add(dep["pkg"])
            stack.append(dep["pkg"])

entries = []
for pid in shipped:
    p = packages[pid]
    if not p["license"]:
        raise SystemExit(f"{p['name']}: no license declared")
    directory = Path(p["manifest_path"]).parent
    holder = p
    if p["name"] in LICENSE_IN:
        holder = next(q for q in packages.values() if q["name"] == LICENSE_IN[p["name"]])
        if (holder["repository"], holder["license"]) != (p["repository"], p["license"]):
            raise SystemExit(f"{p['name']}: {holder['name']} is no longer from the same repository and license")
    entries.append({"name": p["name"], "version": p["version"], "license": p["license"],
                    "text": texts(Path(holder["manifest_path"]).parent, choose(p["license"]))})
    if p["name"] in BUNDLED_C:
        name, version, lic, files = BUNDLED_C[p["name"]]
        entries.append({"name": name, "version": version(p["version"], directory), "license": lic,
                        "text": "\n\n".join((directory / f).read_text() for f in files)})

seven = (root / "vendor/7zip/build-lib.sh").read_text()
version = re.search(r"^VERSION=(\S+)$", seven, re.M).group(1)
tarball = re.search(r"^TARBALL=(\S+)$", seven, re.M).group(1)
entries.append({
    "name": "7-Zip", "version": version, "license": "LGPL-2.1-or-later AND unRAR",
    "text": (root / "vendor/7zip/License.txt").read_text(errors="strict"),
    # LGPL: the library's source, ours included (shim/, built into it).
    "source": f"https://github.com/ip7z/7zip/releases/download/{version}/{tarball}",
})

framework = sparkle / "Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/Versions/B/Resources/Info.plist"
entries.append({
    "name": "Sparkle", "version": plistlib.loads(framework.read_bytes())["CFBundleShortVersionString"],
    "license": "MIT", "text": (sparkle / "LICENSE").read_text(errors="strict"),
})

entries.sort(key=lambda e: e["name"].lower())
out.write_text(json.dumps(entries, ensure_ascii=False, indent=1))
print(f"{len(entries)} third-party components")
