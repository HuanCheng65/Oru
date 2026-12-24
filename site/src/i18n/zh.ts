import type { Text } from "./en";

export const zh: Text = {
  lang: "zh-Hans",
  path: "/zh/",
  title: "Oru，好看又好用的 Mac 压缩软件",
  description: "解压、压缩、预览、编辑，一个 App 就够了。免费开源。",
  download: "下载 Oru",
  requires: "需要 macOS 15 或更高版本",
  downloadIntel: "下载 Intel 版",
  hero: {
    title: "好看又好用的 Mac 压缩软件",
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
    formats: { title: "支持常见格式", text: "加密的压缩包和分卷压缩包也能打开。" },
    passwords: { title: "自动尝试常用密码", text: "密码保存在钥匙串中。", names: ["公司资料", "照片备份", "旧电脑"] },
    finder: { title: "在访达里使用", text: "按空格键预览压缩包里的内容。", menu: ["打开", "显示简介", "拷贝", "解压到此处", "压缩"] },
    names: { title: "文件名不乱码", text: "识别中文、日文、韩文等编码。" },
    install: { title: "安装 App 和字体", text: "从 DMG 或压缩包中直接安装。", button: "安装" },
    recover: { title: "找回完好的文件", text: "ZIP、RAR 或 TAR 损坏、打不开时，仍然可以取出。" },
    list: [
      { title: "更新压缩包", text: "再次压缩同一个文件夹时，只写入新增和改过的文件。" },
      { title: "压缩并拷贝", text: "压缩到剪贴板，在聊天或邮件中粘贴。" },
      { title: "快捷指令", text: "在自动化流程中解压和压缩。" },
      { title: "聚焦搜索", text: "按里面的文件名找到 7z、RAR、ISO 和分卷压缩包。" },
      { title: "嵌套压缩包", text: "在同一个窗口中打开压缩包里的压缩包。" },
      { title: "测试压缩包", text: "不解压，检查压缩包是否完整。" },
    ],
  },
  install: {
    title: "安装 Oru",
    text: "下载磁盘映像，打开后把 Oru 拖到“应用程序”。要让 Oru 默认打开压缩包，请在“设置 › 格式”里选择。",
  },
  releases: { title: "更新说明", description: "Oru 每个版本的新功能和修复。" },
  footer: [
    'Oru 使用 <a href="https://github.com/HuanCheng65/Oru/blob/main/LICENSE">Apache 2.0</a> 许可证，并使用了 <a href="https://www.7-zip.org">7-Zip</a> 等开源软件。',
    '截图中的照片由 <a href="https://commons.wikimedia.org/wiki/User:W.carter">W.carter</a> 拍摄，以 CC0 许可发布。',
  ],
};
