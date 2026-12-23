export const en = {
  lang: "en",
  path: "/",
  title: "Oru, the modern archiver for macOS",
  description: "Extract, compress, preview and edit, all in one app. Free and open source.",
  download: "Download Oru",
  requires: "Requires macOS 26 and Apple silicon",
  hero: {
    title: "The modern archiver for macOS",
    file: "West Coast of Sweden.zip",
    replay: "Replay",
    alt: "An archive is double-clicked, its photos appear in Oru’s mini window, and that expands to the full window",
  },
  browse: [
    {
      title: "Preview without extracting",
      text: "Double-click an archive to see the images and files inside. If you only need a few, drag them out without extracting the rest.",
      image: "select",
      alt: "The full window showing an archive’s photos as icons, beside a preview of the selected one",
    },
    {
      title: "See photos large",
      text: "Go through photos one by one in Gallery view, or switch to icons, a list or columns.",
      image: "gallery",
      alt: "Gallery view, with a large photo above a row of thumbnails",
    },
    {
      title: "Edit archives directly",
      text: "Add, delete, move and rename files in ZIP and 7z archives, without extracting and compressing them again.",
      image: "edit",
      alt: "List view, with a few photos moved to a new folder that isn’t saved yet",
    },
  ],
  compress: {
    title: "Create archives quickly",
    text: "Choose a preset and compress. You can save the settings you use often as presets of your own.",
    choices: [
      { id: "universal", title: "Send to someone", text: "Compress to a ZIP that opens properly on Windows too.", alt: "The compress window with the Universal preset" },
      { id: "backup", title: "Back up files", text: "Compress to 7z and keep Mac file information.", alt: "The compress window with the Backup preset" },
      { id: "server", title: "Upload to a server", text: "Compress to TAR.GZ and keep permissions and file names.", alt: "The compress window with the Server preset" },
      { id: "exclude", title: "Pack a project folder", text: "Exclude the files Git ignores, and see which files may hold keys or passwords.", alt: "The page listing the files that are excluded" },
    ],
  },
  more: {
    title: "More features",
    formats: { title: "Open common formats", text: "Open and extract all of these, including encrypted and split archives." },
    shown: [
      { title: "Works with Finder", text: "Extract and compress from the right-click menu, and press space to preview what’s in an archive.", image: "ql", alt: "An archive’s contents listed in Quick Look" },
      { title: "Readable file names", text: "Detects Chinese, Japanese, Korean and other encodings. You can also choose one yourself.", image: "names", alt: "The mini window showing Japanese file names correctly" },
      { title: "Install apps and fonts", text: "Open a DMG or an archive and install what’s inside with one click.", image: "install", alt: "A DMG open in the mini window, with an Install button" },
      { title: "Type passwords less often", text: "Keep the passwords you use often in your keychain. Oru tries them when you open an encrypted archive, and offers them when you compress.", image: "passwords", alt: "The password book, listing three passwords" },
    ],
    features: [
      { title: "Test archives", text: "Check that an archive is intact without extracting it." },
      { title: "Find with Spotlight", text: "Search for the name of a file inside to find 7z, RAR, ISO and split archives." },
      { title: "Open nested archives", text: "Open an archive inside another in the same window." },
      { title: "Update archives", text: "When you compress a folder again, write only the files that are new or changed." },
      { title: "Recover files", text: "Get the intact files out of a ZIP that’s too damaged to open." },
      { title: "Automate with Shortcuts", text: "Add extracting and compressing to your shortcuts, and let them run by themselves." },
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
