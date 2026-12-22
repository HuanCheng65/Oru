<p align="center"><img src="docs/images/icon.png" width="128" alt="Oru’s icon"></p>
<h1 align="center">Oru</h1>
<p align="center">An archive tool for the Mac.<br>English · <a href="README.zh-Hans.md">简体中文</a></p>

Double-click an archive and a small window shows what is inside. Take out what you need, or extract it all.

<p align="center"><img src="docs/images/mini-en.png" width="520" alt="The mini window, listing the files in an archive"></p>

Expand the window to work on the archive as you would on a folder in Finder.

<p align="center"><img src="docs/images/workspace-en.png" width="860" alt="The full window, with a list of files and a preview of the one selected"></p>

## What it does

- **Look before you extract.** List, icon, column and gallery views, image thumbnails, Quick Look and search. Archives inside archives open in the same window.
- **Edit in place.** Add, delete, rename and move files in ZIP and 7z archives, or open a file in another app and have the changes put back.
- **Readable file names.** Names in ZIP files made on Chinese, Japanese, Korean, Cyrillic or Western Windows are recognized, and you can choose the encoding yourself.
- **Disk images.** Open a DMG like an archive, or in the window its maker designed. Install the app inside with one click: it is copied, and the image is ejected.
- **Apps and fonts.** Install an app straight from its archive, or all the fonts of a font package, without extracting first.
- **Passwords.** Set, change or remove the password of a ZIP or 7z archive. Passwords can be remembered in the keychain.
- **In Finder.** Extract and compress from the right-click menu, and press space to see what an archive holds.

## Formats

| | |
|---|---|
| Open and extract | ZIP, 7z, RAR, TAR, GZIP, BZIP2, XZ, Zstandard, DMG, archives in parts |
| Create and edit | ZIP, 7z |

## Install

Oru needs macOS 26 and a Mac with Apple silicon.

Download the disk image from [Releases](https://github.com/HuanCheng65/Oru/releases/latest), open it and drag Oru to Applications. Oru checks for updates by itself; you can turn that off in Settings.

It does not become the default app for any format until you choose so in Settings › Formats.

## Build

You need Xcode 27, [Rust](https://rustup.rs) and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
cd app
xcodegen generate
xcodebuild -project Oru.xcodeproj -scheme Oru -configuration Release -derivedDataPath build/DD build
```

The first build downloads the 7-Zip source, checks it against a pinned checksum and compiles it. The app ends up in `app/build/DD/Build/Products/Release`.

| Folder | |
|---|---|
| `app` | The app, its Finder and Quick Look extensions, and the engine service (Swift) |
| `core` | The archive engine (Rust) |
| `vendor/7zip` | The 7-Zip library and the C interface to it |

The engine runs in a process of its own, so an archive that crashes it does not take the app down.

[Notes for contributors](docs/NOTES.md) cover how it works, the known limits and how a version is released.

To run the engine’s tests, build the app once, then:

```sh
cd core
ARC_7Z_LIB="$PWD/../vendor/7zip/lib/lib7zarc.dylib" cargo test --release
```

## License

Oru is licensed under the [Apache License 2.0](LICENSE). The code in `vendor/7zip` is under the GNU LGPL, version 2.1 or later. See [NOTICE](NOTICE).

Oru is built on [7-Zip](https://www.7-zip.org), [Sparkle](https://sparkle-project.org) and many Rust packages. The full list is in the app, under About Oru.
