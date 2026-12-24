# Notes for contributors

How to build Oru, how it is put together, what it cannot do yet, and how a version is released.

## Building

You need Xcode 27, [Rust](https://rustup.rs) and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
cd app
xcodegen generate
xcodebuild -project Oru.xcodeproj -scheme Oru -configuration Release -derivedDataPath build/DD build
```

The first build downloads the 7-Zip source, checks it against a pinned checksum and compiles it. The app ends up in `app/build/DD/Build/Products/Release`.

This builds for Apple silicon. For Intel, run `rustup target add x86_64-apple-darwin` once and add `ARCHS=x86_64` to `xcodebuild`.

Build the app once before running the engine’s tests:

```sh
cd core
ARC_7Z_LIB="$PWD/../vendor/7zip/lib/arm64/lib7zarc.dylib" cargo test --release
```

| Folder | |
|---|---|
| `app` | The app, its Finder and Quick Look extensions, and the engine service (Swift) |
| `core` | The archive engine (Rust) |
| `vendor/7zip` | The 7-Zip library and the C interface to it |
| `site` | The website |

## How it works

- **Formats are split between two engines.** ZIP, TAR (compressed or not) and single LZ4, LZIP and Brotli files are read in Rust; everything else goes to 7-Zip, built as a dynamic library. A ZIP that the Rust side cannot represent (split over disks, or with two files of the same name) goes to 7-Zip too. The measurements behind this are in `experiments/engine-eval`.
- **The engine is a separate process**, the XPC service `ArcEngine`. If a decoder crashes, the app stays open and asks for the archive to be opened again. The service is not sandboxed, because it writes beside the archive.
- **Extraction is staged.** Files go to a hidden folder beside the destination and move into place at the end, so cancelling, failing or quitting leaves nothing behind. Paths that leave the destination, and links that point outside it, are refused. Existing files are never overwritten without asking.
- **Quarantine is passed on.** Every extracted file, and every app installed from a disk image, carries the archive's quarantine mark. An installed app is also marked as put in place by its user, as Finder does; without that, macOS runs it from a temporary location.
- **File name encodings** are guessed from all names in an archive together. When the guess is unsure, the window says so and offers the choice.
- **Saving writes a new file** beside the archive and replaces the old one in a single step.
- **Excluding files** follows Git’s rules without running Git, and reads its index so that tracked files stay. The compress window shows the result of the same scan that compressing uses.
- **Disk images** are attached with `hdiutil`, out of sight, while their window is open. An image already attached in Finder is used where it is and left there.

## Known limits

- Editing works for ZIP and 7z only. Archives in parts, and ZIPs with two files of the same name, have to be saved as a new archive first.
- Updating an archive from the compress window is not offered for archives in parts, or when Mac info is kept: files added to an archive carry none.
- Files can be recovered from ZIP, RAR and TAR archives too damaged to open. From a 7z only pictures and PDFs can, without their names, since its list of files is at the end. Encrypted files found in a damaged ZIP are checked only when they are extracted.
- Self-extracting `.exe` archives may not open: the format is recognized from the start of the file.
- Extended attributes in TAR archives are restored when macOS or Oru wrote them (as `._` files), not when they are in pax headers.
- Excluding the files Git ignores fails in a repository with a split index.
- A ZIP loses two details when its password changes: Unix user and group IDs, and comments on single entries.
- Changing the password of a 7z archive needs free space for its extracted contents.
- Compressing to 7z uses much memory: about 1.4 GB at the Standard level and 2.3 GB at Smaller, on a 10-core Mac.
- Quick Look cannot list archives in parts, as its sandbox reads only the file being shown.
- In iCloud Drive folders, macOS does not show extensions in the right-click menu. The same commands are under Services.
- If the engine service crashes within 10 seconds of starting, macOS delays its restart until the 10 seconds are over.
- Any program on the Mac can ask Oru to extract or compress through an `oru://` link, as Oru's Finder extension does. The result is the same as choosing the command in Finder.

## Website

`site` holds the website, built with [Astro](https://astro.build) from two pages and a file of text for each language (`src/i18n`). It needs the Node version in `.nvmrc`. In that folder, `npm install` once, then `npm run dev` shows it and `npm run deploy` puts it on oru.rion.moe.

## Releasing a version

Updates are offered through [Sparkle](https://sparkle-project.org). Installed copies read `appcast.xml` from the latest GitHub release.

1. Raise `CFBundleShortVersionString` and `CFBundleVersion` in `app/project.yml`, in all four targets.
2. Run `app/scripts/release.sh`. Its header lists the certificate, credentials and key it needs. It signs, notarizes and packs the app, and writes the signed feed.
3. Describe the version in `site/src/releases/<version>.en.md` and `.zh.md`, which the page of release notes shows once the website is deployed.
4. Create the GitHub release `v<version>` with the four files in `app/build/release`: a disk image and an update feed for Apple silicon, and the same for Intel, and the same notes in both languages.

Without the private key, installed copies refuse the update.
