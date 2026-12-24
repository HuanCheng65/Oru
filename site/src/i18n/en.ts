export const en = {
  lang: "en",
  path: "/",
  title: "Oru, a beautifully simple archiver for Mac",
  description: "Extract, compress, preview and edit, all in one app. Free and open source.",
  download: "Download Oru",
  requires: "Requires macOS 15 or later",
  downloadIntel: "Download for Intel",
  hero: {
    title: "A beautifully simple archiver for Mac",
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
    formats: { title: "Open common formats", text: "Including encrypted and split archives." },
    passwords: { title: "Your passwords, tried for you", text: "Kept in your keychain.", names: ["Work files", "Photo backup", "Old Mac"] },
    finder: { title: "Works with Finder", text: "Press space to look inside.", menu: ["Open", "Get Info", "Copy", "Extract Here", "Compress"] },
    names: { title: "Readable file names", text: "Detects Chinese, Japanese, Korean and other encodings." },
    install: { title: "Install apps and fonts", text: "Straight from a DMG or an archive.", button: "Install" },
    recover: { title: "Recover intact files", text: "Even from a ZIP, RAR or TAR too damaged to open." },
    list: [
      { title: "Update archives", text: "Compress a folder again and write only the new and changed files." },
      { title: "Compress and Copy", text: "Compress to the clipboard, then paste into a chat or an email." },
      { title: "Shortcuts", text: "Extract and compress as part of your automations." },
      { title: "Spotlight", text: "Find 7z, RAR, ISO and split archives by the names of the files inside." },
      { title: "Nested archives", text: "Open an archive inside another in the same window." },
      { title: "Test archives", text: "Check that an archive is intact without extracting it." },
    ],
  },
  install: {
    title: "Get Oru",
    text: "Download the disk image, open it and drag Oru to Applications. To open archives with Oru by default, choose the formats in Settings › Formats.",
  },
  releases: { title: "Release Notes", description: "New features and fixes in each version of Oru." },
  // HTML: the links are part of the sentences.
  footer: [
    'Oru is licensed under <a href="https://github.com/HuanCheng65/Oru/blob/main/LICENSE">Apache 2.0</a> and uses <a href="https://www.7-zip.org">7-Zip</a> and other open source software.',
    'The photos in the screenshots are by <a href="https://commons.wikimedia.org/wiki/User:W.carter">W.carter</a>, released under CC0.',
  ],
};

export type Text = typeof en;
