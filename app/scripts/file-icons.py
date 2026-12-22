#!/usr/bin/env python3
"""Draws the icons of the files Oru opens, into Resources/FileIcons.

Each family of formats is a sheet of paper in one colour, folded its own way:
a zip's teeth, a 7, a stack, a tape (tar is "tape archive"), a disc, and Oru's
own fold for the rest. What keeps them one family:
  - a few large sheets, light to deep, that run off the page; no small parts
  - light from the top left, one crease and one shadow for all
  - the format's name at the bottom left; none in the sizes of a list, where
    the colour and the fold tell

Usage: scripts/file-icons.py   (needs Google Chrome, which draws them)
The .icns files are kept in the repository: run it only to change them.
"""
import base64
import html
import math
import pathlib
import re
import subprocess
import tempfile

OUT = pathlib.Path(__file__).resolve().parent.parent / "Resources/FileIcons"
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

# Light, middle, deep and darkest of each colour.
BLUE = "#8fc1ff", "#4a90fa", "#2461e2", "#123896"
GREEN = "#7fe0b2", "#2bbd80", "#0d9061", "#065238"
PURPLE = "#c9a8ff", "#9866f4", "#6d3ad8", "#3c1c94"
ORANGE = "#ffcf8a", "#ff9f43", "#ee7d14", "#c25a05"
SILVER = "#d5dce8", "#98a5b9", "#66748b", "#323d50"
NIGHT = "#a9b9e0", "#5d74b4", "#34488a", "#161f42"

# The size in pixels of each file an .icns is made from.
SIZES = {"16x16": 16, "16x16@2x": 32, "32x32": 32, "32x32@2x": 64,
         "128x128": 128, "128x128@2x": 256, "256x256@2x": 512}
SMALL = 64


def gradient(name, start, end, x2=1, y2=1):
    return (f'<linearGradient id="{name}" x1="0" y1="0" x2="{x2}" y2="{y2}">'
            f'<stop offset="0" stop-color="{start}"/><stop offset="1" stop-color="{end}"/></linearGradient>')


def shadow(name, dx, dy):
    return (f'<filter id="{name}" x="-30%" y="-30%" width="160%" height="160%">'
            f'<feDropShadow dx="{dx}" dy="{dy}" stdDeviation="22" flood-color="#060d22" flood-opacity=".38"/></filter>')


def polygon(points, fill, extra=""):
    return f'<polygon points="{" ".join(f"{x:.1f},{y:.1f}" for x, y in points)}" fill="{fill}" {extra}/>'


def sheet(points, fill, casts="down"):
    """A sheet lying on what was drawn before it."""
    return (f'<g filter="url(#{casts})">{polygon(points, f"url(#{fill})")}</g>'
            + polygon(points, "none", 'stroke="#fff" stroke-opacity=".5" stroke-width="4"'))


def ground(fill):
    return f'<rect width="1024" height="1024" fill="url(#{fill})"/>'


def teeth(small, colors):
    count = 3 if small else 5
    step = 880 / count

    def edge(x):
        points = [(-60, -300)]
        for i in range(-1, count + 1):
            points += [(x, 64 + i * step), (x + step / 2, 64 + (i + .5) * step)]
        return points + [(x, 64 + (count + 1) * step), (-60, 1300)]
    x = (500 if small else 520) - step / 4
    return ground("light") + sheet(edge(x + (150 if small else 120)), "middle", "right") + sheet(edge(x), "deepening", "right")


def seven(small, colors):
    y = 330 if small else 316
    return (ground("deep")
            + sheet([(1000, 120), (1000, y - 60), (880, y + 110), (470, 1010), (70, 1010), (620, 120)], "medium", "right")
            + sheet([(-60, -60), (1100, -60), (1100, y), (-60, y)], "light"))


def stack(small, colors):
    layers = [(330, "middle"), (630, "deep")] if small else [(262, "middle"), (462, "medium"), (662, "deep")]
    return ground("light") + "".join(
        sheet([(-60, y + 336), (512, y), (1084, y + 336), (1084, 1300), (-60, 1300)], fill, "up") for y, fill in layers)


def tape(small, colors):
    x, w = 790, 300 if small else 250
    return (ground("deep") + sheet([(x, 470), (x, 470 + w), (-140, 1150 + w), (-140, 1150)], "medium")
            + sheet([(-60, -160), (x, 470), (x, 470 + w), (-60, -160 + w)], "light"))


def disc(small, colors):
    cx, cy, r = (560, 440, 440) if small else (590, 350, 446)
    light, middle, deep, _ = colors
    tones = light, middle, deep, middle, light, "#ffffff", "#f3f6fb", "#dfe5ef"

    def corner(r, i):
        return cx + r * math.cos(math.pi / 8 + i * math.pi / 4), cy + r * math.sin(math.pi / 8 + i * math.pi / 4)
    crease = 'stroke="#fff" stroke-opacity=".5" stroke-width="4"'
    facets = "".join(polygon([(cx, cy), corner(r, i), corner(r, i + 1)], tones[i], crease) for i in range(8))
    return ground("deep") + f'<g filter="url(#down)">{facets}</g>' + polygon([corner(r * .27, i) for i in range(8)], "url(#deep)", crease)


def oru(small, colors):
    """The app's mark: four sheets round an opening, each over the next."""
    cx, cy, r = (560, 440, 124) if small else (600, 372, 104)
    far = 1400
    left, top, right, bottom = (cx - r, cy), (cx, cy - r), (cx + r, cy), (cx, cy + r)
    out = ""
    for name, fill, start, along, across, points in [
        ("a", "light", left, (-1, 1), (-1, -1), [left, (left[0] - far, left[1] + far), (left[0] - 2 * far, left[1] - far), (top[0] - far, top[1] - far), top]),
        ("b", "middle", top, (-1, -1), (1, -1), [top, (top[0] - far, top[1] - far), (top[0] + far, top[1] - 2 * far), (right[0] + far, right[1] - far), right]),
        ("c", "deep", right, (1, -1), (1, 1), [right, (right[0] + far, right[1] - far), (right[0] + 2 * far, right[1] + far), (bottom[0] + far, bottom[1] + far), bottom]),
        ("d", "medium", bottom, (1, 1), (-1, 1), [bottom, (bottom[0] + far, bottom[1] + far), (bottom[0] - far, bottom[1] + 2 * far), (left[0] - far, left[1] + far), left]),
    ]:
        # The neighbour lies over this sheet along one edge: its shadow falls here.
        w = 110 / 2 ** .5
        x, y = start
        end = x + across[0] * w, y + across[1] * w
        stops = "".join(f'<stop offset="{at}" stop-color="#060d22" stop-opacity="{.42 * k:.3f}"/>'
                        for at, k in [(0, 1), (.1, .68), (.25, .36), (.45, .16), (.7, .045), (1, 0)])
        out += (f'<linearGradient id="s{name}" gradientUnits="userSpaceOnUse" x1="{x}" y1="{y}" x2="{end[0]}" y2="{end[1]}">{stops}</linearGradient>'
                f'<clipPath id="c{name}">{polygon(points, "#000")}</clipPath><g clip-path="url(#c{name})">'
                f'<rect width="1024" height="1024" fill="url(#{fill})"/>')
        a = x - along[0] * 200, y - along[1] * 200
        b = x + along[0] * far, y + along[1] * far
        out += polygon([a, b, (b[0] + across[0] * w, b[1] + across[1] * w), (a[0] + across[0] * w, a[1] + across[1] * w)], f"url(#s{name})")
        out += f'</g><path d="M{x} {y} L{b[0]} {b[1]}" stroke="#fff" stroke-opacity=".5" stroke-width="4"/>'
    return out + polygon([left, top, right, bottom], "url(#opening)")


def draw(fold, colors, label, small):
    light, middle, deep, darkest = colors
    # The page of a small icon has its edges on whole pixels.
    x0, x1, y1 = (160, 864, 960) if small else (176, 848, 944)
    page = f'x="{x0}" y="64" width="{x1 - x0}" height="{y1 - 64}" rx="60"'
    text = "" if small or not label else (
        f'<text x="238" y="880" font-family="-apple-system" font-weight="800" font-size="128" letter-spacing="1" fill="#fff">{label}</text>')
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><defs>'
            + gradient("light", "#ffffff", light) + gradient("middle", light, middle) + gradient("medium", middle, deep)
            + gradient("deep", deep, darkest) + gradient("deepening", middle, deep, x2=0) + gradient("opening", darkest, "#0b1222")
            + shadow("down", 0, 16) + shadow("right", 16, 8) + shadow("up", 0, -14)
            + '<filter id="lift" x="-20%" y="-20%" width="140%" height="140%"><feDropShadow dx="0" dy="12" stdDeviation="14" flood-color="#0a1430" flood-opacity=".3"/></filter>'
            + f'<clipPath id="page"><rect {page}/></clipPath></defs><g filter="url(#lift)"><rect {page} fill="#fff"/></g>'
            + f'<g clip-path="url(#page)">{fold(small, colors)}{text}</g>'
            + f'<rect {page} fill="none" stroke="{darkest}" stroke-opacity=".3" stroke-width="4"/></svg>')


ICONS = {
    "ZIP": (teeth, BLUE, "ZIP"),
    "7Z": (seven, GREEN, "7Z"),
    "RAR": (stack, PURPLE, "RAR"),
    **{n: (tape, ORANGE, n) for n in ("TAR", "GZ", "TGZ", "BZ2", "XZ", "ZST", "BR", "LZ4", "LZMA", "LZ", "Z")},
    **{n: (disc, SILVER, n) for n in ("DMG", "ISO")},
    **{n: (oru, NIGHT, n) for n in ("LZH", "CAB", "ARJ", "DEB", "RPM", "XAR", "CPIO", "JAR", "WAR", "APK", "CBZ", "CBR")},
    "Archive": (oru, NIGHT, ""),
}


def main():
    jobs = [(name, file, size, draw(*ICONS[name], size <= SMALL)) for name in ICONS for file, size in SIZES.items()]
    images = "".join(f'<img data-size="{size}" src="data:image/svg+xml;base64,{base64.b64encode(svg.encode()).decode()}">'
                     for _, _, size, svg in jobs)
    script = """onload = () => { document.body.innerHTML = [...document.images].map(i => {
        const c = document.createElement('canvas'); c.width = c.height = i.dataset.size;
        c.getContext('2d').drawImage(i, 0, 0, c.width, c.height); return `<p>${c.toDataURL()}</p>` }).join('') }"""
    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)
        (tmp / "icons.html").write_text(f'<meta charset="utf-8"><body>{images}<script>{script}</script>')
        dom = subprocess.run([CHROME, "--headless=new", f"--user-data-dir={tmp}/profile", "--disable-gpu", "--dump-dom",
                              f"file://{tmp}/icons.html"], check=True, capture_output=True, text=True).stdout
        drawn = re.findall(r"<p>data:image/png;base64,([^<]+)</p>", dom)
        if len(drawn) != len(jobs):
            raise SystemExit(f"Chrome drew {len(drawn)} of {len(jobs)} images")
        OUT.mkdir(exist_ok=True)
        for (name, file, _, _), png in zip(jobs, drawn):
            folder = tmp / f"{name}.iconset"
            folder.mkdir(exist_ok=True)
            (folder / f"icon_{file}.png").write_bytes(base64.b64decode(html.unescape(png)))
        for name in ICONS:
            subprocess.run(["iconutil", "-c", "icns", "-o", OUT / f"{name}.icns", tmp / f"{name}.iconset"], check=True)


if __name__ == "__main__":
    main()
