# Notes for contributors

How Oru is put together, what it cannot do yet, and how a version is released.

## How it works

- **Formats are split between two engines.** ZIP and TAR (with its GZIP, BZIP2, XZ and Zstandard forms) are read in Rust; everything else goes to 7-Zip, built as a dynamic library. A ZIP that the Rust side cannot represent (split over disks, or with two files of the same name) goes to 7-Zip too. The measurements behind this are in `experiments/engine-eval`.
- **The engine is a separate process**, the XPC service `ArcEngine`. If a decoder crashes, the app stays open and asks for the archive to be opened again. The service is not sandboxed, because it writes beside the archive.
- **Extraction is staged.** Files go to a hidden folder beside the destination and move into place at the end, so cancelling, failing or quitting leaves nothing behind. Paths that leave the destination, and links that point outside it, are refused. Existing files are never overwritten without asking.
- **Quarantine is passed on.** Every extracted file, and every app installed from a disk image, carries the archive's quarantine mark.
- **File name encodings** are guessed from all names in an archive together. When the guess is unsure, the window says so and offers the choice.
- **Saving writes a new file** beside the archive and replaces the old one in a single step.
- **Disk images** are attached with `hdiutil`, out of sight, while their window is open. An image already attached in Finder is used where it is and left there.

## Known limits

- Editing works for ZIP and 7z only. Archives in parts, and ZIPs with two files of the same name, have to be saved as a new archive first.
- ZIP archives cannot be split into parts when compressing.
- Self-extracting `.exe` archives may not open: the format is recognized from the start of the file.
- Extended attributes stored in TAR archives are not restored.
- A ZIP loses two details when its password changes: Unix user and group IDs, and comments on single entries.
- Changing the password of a 7z archive needs free space for its extracted contents.
- Compressing to 7z uses much memory: about 1.4 GB at the Standard level and 2.3 GB at Smaller, on a 10-core Mac.
- Quick Look cannot list archives in parts, as its sandbox reads only the file being shown.
- In iCloud Drive folders, macOS does not show extensions in the right-click menu. The same commands are under Services.
- If the engine service crashes within 10 seconds of starting, macOS delays its restart until the 10 seconds are over.
- Any program on the Mac can ask Oru to extract or compress through an `oru://` link, as Oru's Finder extension does. The result is the same as choosing the command in Finder.

## Releasing a version

Updates are offered through [Sparkle](https://sparkle-project.org). Installed copies read `appcast.xml` from the latest GitHub release.

1. Raise `CFBundleShortVersionString` and `CFBundleVersion` in `app/project.yml`, in all four targets.
2. Run `app/scripts/release.sh`. Its header lists the certificate, credentials and key it needs. It signs, notarizes and packs the app, and writes the signed feed.
3. Create the GitHub release `v<version>` with `Oru-<version>.dmg` and `appcast.xml` from `app/build/release`.

Without the private key, installed copies refuse the update.
