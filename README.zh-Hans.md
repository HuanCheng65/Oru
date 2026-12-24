<p align="center"><img src="docs/images/icon.png" width="128" alt="Oru 的图标"></p>
<h1 align="center">Oru</h1>
<p align="center"><b>好看又好用的 Mac 压缩软件</b></p>
<p align="center">解压、压缩、预览、编辑，一个 App 就够了。免费开源。</p>
<p align="center"><a href="https://github.com/HuanCheng65/Oru/releases/latest"><b>下载 Oru</b></a><br><sub>需要 macOS 15 或更高版本。Intel Mac 请下载文件名带“Intel”的版本。</sub></p>
<p align="center"><a href="README.md">English</a></p>

<p align="center"><img src="docs/images/hero-zh.png" width="960" alt="Oru 的完整窗口和迷你窗口，显示压缩包里的照片"></p>

## 支持常见格式

ZIP、7z、RAR、TAR、GZIP、BZIP2、XZ、Zstandard、DMG、ISO 等格式都能打开和解压，包括加密的压缩包和分卷压缩包。

## 不解压也能预览

双击压缩包，就能查看里面的图片和文件。只需要其中几个时，直接拖出来，不用全部解压。

## 直接编辑压缩包

在 ZIP 和 7z 里添加、删除、移动和重新命名文件，不用先解压再重新压缩。

<p align="center"><img src="docs/images/edit-zh.png" width="960" alt="完整窗口，左边是压缩包里的文件，右边是选中照片的预览"></p>

## 快速创建压缩包

压缩成 ZIP、7z 或 TAR，可以设置密码和分卷。默认去掉 macOS 的隐藏文件，并调整 Windows 不支持的文件名，在 Windows 上也能正常打开。常用的设置可以保存为预设。

要发给别人时，可以压缩到剪贴板，再直接粘贴到聊天或邮件里。

压缩项目文件夹时，可以排除 Git 忽略的文件。如果里面可能有密钥或密码，Oru 会提醒你。

<p align="center"><img src="docs/images/compress-zh.png" width="960" alt="压缩窗口，可以选择格式、位置和密码"></p>

## 在访达里使用

用右键菜单解压和压缩，按空格键预览压缩包里的内容。

## 更多功能

- **测试压缩包**：不用解压，就能检查压缩包是否完整。
- **文件名编码**：自动识别中文、日文、韩文等编码，避免文件名乱码，也可以手动选择。
- **安装 App 和字体**：打开 DMG 或压缩包，点一下就能安装。
- **密码本**：把常用密码存在钥匙串里，打开加密的压缩包时会自动尝试，压缩时也能直接选用。压缩包的密码也可以随时更改或去掉。
- **聚焦搜索**：搜索里面的文件名，就能找到 7z、RAR、ISO 和分卷压缩包。
- **嵌套压缩包**：压缩包里还有压缩包时，可以在同一个窗口里直接打开。
- **合并和更新**：解压时可以并入已有的文件夹；再次压缩同一个文件夹时，可以只写入新增和改过的文件。
- **损坏的压缩包**：有文件损坏时，其余的照常解压。ZIP、RAR 或 TAR 损坏、打不开时，仍然可以取出里面完好的文件；7z 可以找回图片和 PDF。
- **快捷指令**：把解压和压缩加入“快捷指令”，自动完成重复的操作。

## 安装

[下载](https://github.com/HuanCheng65/Oru/releases/latest)磁盘映像，打开后把 Oru 拖到“应用程序”。要让 Oru 默认打开压缩包，请在“设置 › 格式”里选择。

---

Oru 使用 [Apache 2.0](LICENSE) 许可证，并使用了 [7-Zip](https://www.7-zip.org) 等开源软件，详见 [NOTICE](NOTICE)。构建方法和实现细节见[开发说明](docs/NOTES.md)（英文）。
