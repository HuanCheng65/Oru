export const en = {
  lang: "en",
  path: "/",
  title: "Oru, the modern archiver for macOS",
  description: "Extract, compress, preview and edit, all in one app. Free and open source.",
  download: "Download Oru",
  requires: "Requires macOS 26 and Apple silicon",
  hero: {
    title: "The modern archiver for macOS",
    image: "/images/hero-en.avif",
    alt: "Oru’s full window and mini window, showing the photos inside an archive",
  },
  basics: [
    {
      title: "Open common formats",
      text: "ZIP, 7z, RAR, TAR, GZIP, BZIP2, XZ, Zstandard, DMG, ISO and more, including encrypted and split archives.",
    },
    {
      title: "Preview without extracting",
      text: "Double-click an archive to see the images and files inside. If you only need a few, drag them out without extracting the rest.",
    },
  ],
  edit: {
    title: "Edit archives directly",
    text: "Add, delete, move and rename files in ZIP and 7z archives, without extracting and compressing them again.",
    image: "/images/edit-en.avif",
    alt: "The full window, listing an archive’s files beside a preview of the selected photo",
  },
  compress: {
    title: "Create archives quickly",
    text: [
      "Compress to ZIP, 7z or TAR, set a password, or split the archive into parts. By default, your archives open properly on Windows too. Save the settings you use often as a preset.",
      "When you compress a project folder, you can exclude the files Git ignores. If there may be keys or passwords inside, Oru points them out.",
    ],
    image: "/images/compress-en.avif",
    alt: "The compress window, and the page listing the files that are excluded",
  },
  more: {
    title: "More features",
    features: [
      { title: "Works with Finder", text: "Extract and compress from the right-click menu, and press space to preview what’s in an archive." },
      { title: "Test archives", text: "Check that an archive is intact without extracting it." },
      { title: "File name encodings", text: "Detects Chinese, Japanese, Korean and other encodings so file names aren’t garbled. You can also choose one yourself." },
      { title: "App and font installation", text: "Open a DMG or an archive and install what’s inside with one click." },
      { title: "Passwords", text: "Save archive passwords in your keychain, and change or remove them at any time." },
      { title: "Nested archives", text: "Open an archive inside another in the same window." },
    ],
  },
  install: {
    title: "Get Oru",
    text: "Download the disk image, open it and drag Oru to Applications. To open archives with Oru by default, choose the formats in Settings › Formats.",
  },
  // HTML: the links are part of the sentences.
  footer: [
    'Oru is licensed under <a href="https://github.com/HuanCheng65/Oru/blob/main/LICENSE">Apache 2.0</a> and uses <a href="https://www.7-zip.org">7-Zip</a> and other open source software.',
    'The photos in the screenshots are by <a href="https://commons.wikimedia.org/wiki/User:W.carter">W.carter</a>, released under CC0.',
  ],
};

export type Text = typeof en;
