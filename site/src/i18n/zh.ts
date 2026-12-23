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
    file: "瑞典西海岸.zip",
    replay: "重播",
    alt: "双击压缩包，照片显示在 Oru 的小窗口里，再展开成完整窗口",
  },
  browse: [
    {
      title: "不解压也能预览",
      text: "双击压缩包，就能查看里面的图片和文件。只需要其中几个时，直接拖出来，不用全部解压。",
      image: "select",
      alt: "完整窗口，压缩包里的照片显示为图标，右边是选中照片的预览",
    },
    {
      title: "浏览大图",
      text: "用画廊视图逐张查看照片。也可以换成图标、列表或分栏视图。",
      image: "gallery",
      alt: "画廊视图，上面是一张大照片，下面是一排缩略图",
    },
    {
      title: "直接编辑压缩包",
      text: "在 ZIP 和 7z 里添加、删除、移动和重新命名文件，不用先解压再重新压缩。",
      image: "edit",
      alt: "列表视图，几张照片移到了新建的文件夹里，还没有保存",
    },
  ],
  compress: {
    title: "快速创建压缩包",
    text: "选一个预设就能开始压缩。你常用的设置，也可以保存为预设。",
    choices: [
      { id: "universal", title: "发给别人", text: "压缩成 ZIP，在 Windows 上也能正常打开。", alt: "压缩窗口，选中“通用”预设" },
      { id: "backup", title: "备份文件", text: "压缩成 7z，保留文件的 Mac 信息。", alt: "压缩窗口，选中“备份”预设" },
      { id: "server", title: "上传到服务器", text: "压缩成 TAR.GZ，保留权限和文件名。", alt: "压缩窗口，选中“服务器”预设" },
      { id: "exclude", title: "打包项目文件夹", text: "排除 Git 忽略的文件，并提醒你可能包含密钥或密码的文件。", alt: "“排除文件”页面，列出不压缩的文件" },
    ],
  },
  more: {
    title: "更多功能",
    formats: { title: "支持常见格式", text: "都能打开和解压，包括加密的压缩包和分卷压缩包。" },
    shown: [
      { title: "在访达里使用", text: "用右键菜单解压和压缩，按空格键预览压缩包里的内容。", image: "ql", alt: "快速查看里的压缩包内容列表" },
      { title: "文件名不乱码", text: "自动识别中文、日文、韩文等编码，也可以手动选择。", image: "names", alt: "小窗口，正确显示日文文件名" },
      { title: "安装 App 和字体", text: "打开 DMG 或压缩包，点一下就能安装。", image: "install", alt: "小窗口打开一个 DMG，右下角是“安装”按钮" },
      { title: "不用反复输入密码", text: "把常用密码存在钥匙串里，打开加密的压缩包时会自动尝试，压缩时也能直接选用。", image: "passwords", alt: "密码本，列出三个常用密码" },
    ],
    features: [
      { title: "测试压缩包", text: "不用解压，就能检查压缩包是否完整。" },
      { title: "用聚焦搜索查找", text: "搜索里面的文件名，就能找到 7z、RAR、ISO 和分卷压缩包。" },
      { title: "嵌套压缩包", text: "压缩包里还有压缩包时，可以在同一个窗口里直接打开。" },
      { title: "更新压缩包", text: "再次压缩同一个文件夹时，可以只写入新增和改过的文件。" },
      { title: "找回文件", text: "ZIP 损坏、打不开时，仍然可以取出里面完好的文件。" },
      { title: "支持快捷指令", text: "把解压和压缩加入“快捷指令”，自动完成重复的操作。" },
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
