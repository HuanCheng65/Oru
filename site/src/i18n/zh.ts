import type { Text } from "./en";

export const zh: Text = {
  lang: "zh-Hans",
  path: "/zh/",
  title: "Oru，为 macOS 打造的现代压缩软件",
  description: "解压、压缩、预览、编辑，一个 App 就够了。免费开源。",
  download: "下载 Oru",
  requires: "需要 macOS 26 和 Apple 芯片",
  hero: {
    title: "为 macOS 打造的现代压缩软件",
    image: "/images/hero-zh.avif",
    alt: "Oru 的完整窗口和迷你窗口，显示压缩包里的照片",
  },
  basics: [
    {
      title: "支持常见格式",
      text: "ZIP、7z、RAR、TAR、GZIP、BZIP2、XZ、Zstandard、DMG、ISO 等格式都能打开和解压，包括加密的压缩包和分卷压缩包。",
    },
    {
      title: "不解压也能预览",
      text: "双击压缩包，就能查看里面的图片和文件。只需要其中几个时，直接拖出来，不用全部解压。",
    },
  ],
  edit: {
    title: "直接编辑压缩包",
    text: "在 ZIP 和 7z 里添加、删除、移动和重新命名文件，不用先解压再重新压缩。",
    image: "/images/edit-zh.avif",
    alt: "完整窗口，左边是压缩包里的文件，右边是选中照片的预览",
  },
  compress: {
    title: "快速创建压缩包",
    text: [
      "压缩成 ZIP、7z 或 TAR，可以设置密码和分卷，默认在 Windows 上也能正常打开。常用的设置可以保存为预设。",
      "压缩项目文件夹时，可以排除 Git 忽略的文件。如果里面可能有密钥或密码，Oru 会提醒你。",
    ],
    image: "/images/compress-zh.avif",
    alt: "压缩窗口，以及列出被排除文件的页面",
  },
  more: {
    title: "更多功能",
    features: [
      { title: "在访达里使用", text: "用右键菜单解压和压缩，按空格键预览压缩包里的内容。" },
      { title: "测试压缩包", text: "不用解压，就能检查压缩包是否完整。" },
      { title: "文件名编码", text: "自动识别中文、日文、韩文等编码，避免文件名乱码，也可以手动选择。" },
      { title: "安装 App 和字体", text: "打开 DMG 或压缩包，点一下就能安装。" },
      { title: "密码管理", text: "把压缩包的密码保存在钥匙串里，也可以随时更改或去掉密码。" },
      { title: "包中包", text: "压缩包里的压缩包，可以在同一个窗口里打开。" },
    ],
  },
  install: {
    title: "安装 Oru",
    text: "下载磁盘映像，打开后把 Oru 拖到“应用程序”。要让 Oru 默认打开压缩包，请在“设置 › 格式”里选择。",
  },
  footer: [
    'Oru 使用 <a href="https://github.com/HuanCheng65/Oru/blob/main/LICENSE">Apache 2.0</a> 许可证，并使用了 <a href="https://www.7-zip.org">7-Zip</a> 等开源软件。',
    '截图中的照片由 <a href="https://commons.wikimedia.org/wiki/User:W.carter">W.carter</a> 拍摄，以 CC0 许可发布。',
  ],
};
