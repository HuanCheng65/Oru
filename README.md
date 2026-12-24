<p align="center"><img src="docs/images/icon.png" width="128" alt="Oru’s icon"></p>
<h1 align="center">Oru</h1>
<p align="center"><b>A beautifully simple archiver for Mac.</b></p>
<p align="center">Extract, compress, preview and edit, all in one app. Free and open source.</p>
<p align="center"><a href="https://github.com/HuanCheng65/Oru/releases/latest"><b>Download Oru</b></a><br><sub>Requires macOS 15 or later. For an Intel Mac, choose the file with “Intel” in its name.</sub></p>
<p align="center"><a href="README.zh-Hans.md">简体中文</a></p>

<p align="center"><img src="docs/images/hero-en.png" width="960" alt="Oru’s full window and mini window, showing the photos inside an archive"></p>

## Open common formats

Open and extract ZIP, 7z, RAR, TAR, GZIP, BZIP2, XZ, Zstandard, DMG, ISO and more, including encrypted and split archives.

## Preview without extracting

Double-click an archive to see the images and files inside. If you only need a few, drag them out without extracting the rest.

## Edit archives directly

Add, delete, move and rename files in ZIP and 7z archives, without extracting and compressing them again.

<p align="center"><img src="docs/images/edit-en.png" width="960" alt="The full window, listing an archive’s files beside a preview of the selected photo"></p>

## Create archives quickly

Compress to ZIP, 7z or TAR, set a password, or split the archive into parts. By default, Oru leaves out hidden macOS files and fixes file names Windows doesn’t support, so your archives open properly there too. Save the settings you use often as a preset.

To send an archive to someone, compress it to the clipboard and paste it into a chat or an email.

When you compress a project folder, you can exclude the files Git ignores. If there may be keys or passwords inside, Oru points them out.

<p align="center"><img src="docs/images/compress-en.png" width="960" alt="The compress window, with format, location and password"></p>

## Works with Finder

Extract and compress from the right-click menu, and press space to preview what’s in an archive.

## More features

- **Test archives**: Check that an archive is intact without extracting it.
- **File name encodings**: Detects Chinese, Japanese, Korean and other encodings so file names aren’t garbled. You can also choose one yourself.
- **App and font installation**: Open a DMG or an archive and install what’s inside with one click.
- **Password book**: Keep the passwords you use often in your keychain. Oru tries them when you open an encrypted archive, and offers them when you compress. You can also change or remove an archive’s password at any time.
- **Spotlight**: Search for the name of a file inside to find 7z, RAR, ISO and split archives.
- **Nested archives**: Open an archive inside another in the same window.
- **Merge and update**: Extract into a folder that’s already there. When you compress a folder again, write only the files that are new or changed.
- **Damaged archives**: If some files are damaged, the rest are still extracted. You can also get the intact files out of a ZIP, RAR or TAR that’s too damaged to open, and pictures and PDFs out of a 7z.
- **Shortcuts**: Add extracting and compressing to your shortcuts, and let them run by themselves.

## Install

[Download](https://github.com/HuanCheng65/Oru/releases/latest) the disk image, open it and drag Oru to Applications. To open archives with Oru by default, choose the formats in Settings › Formats.

---

Oru is licensed under [Apache 2.0](LICENSE) and uses [7-Zip](https://www.7-zip.org) and other open source software; see [NOTICE](NOTICE). For building and how it works, see the [development notes](docs/NOTES.md).
