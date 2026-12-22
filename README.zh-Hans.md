<p align="center"><img src="docs/images/icon.png" width="128" alt="Oru 的图标"></p>
<h1 align="center">Oru</h1>
<p align="center">Mac 上的压缩包工具。<br><a href="README.md">English</a> · 简体中文</p>

双击压缩包，会弹出一个小窗口，列出里面的文件。可以只取需要的，也可以全部解压。

<p align="center"><img src="docs/images/mini-zh.png" width="520" alt="迷你窗口，列出压缩包里的文件"></p>

展开窗口后，可以像在访达里管理文件夹一样管理压缩包。

<p align="center"><img src="docs/images/workspace-zh.png" width="860" alt="完整窗口，左边是文件列表，右边是选中文件的预览"></p>

## 功能

- **先看再解压**：列表、图标、分栏、画廊四种视图，支持图片缩略图、快速查看和搜索。包里的压缩包在同一个窗口里打开。
- **直接编辑**：在 ZIP 和 7z 里添加、删除、重新命名和移动文件；用别的 App 改过的文件，也可以存回压缩包。
- **文件名不乱码**：能识别中文、日文、韩文、西里尔文和西文 Windows 打包的 ZIP，也可以自己选编码。
- **磁盘映像**：DMG 可以当压缩包看，也可以按作者设计的窗口显示。点一下就能安装里面的 App，装完自动推出映像。
- **App 和字体**：压缩包里是 App 或字体时，点一下就能安装，不用先解压。
- **密码**：为 ZIP 和 7z 设置、更改或去掉密码。密码可以记在钥匙串里。
- **访达**：用右键菜单解压和压缩，按空格键查看压缩包里有什么。

## 格式

| | |
|---|---|
| 打开和解压 | ZIP、7z、RAR、TAR、GZIP、BZIP2、XZ、Zstandard、DMG、分卷压缩包 |
| 创建和编辑 | ZIP、7z |

## 安装

需要 macOS 26 和搭载 Apple 芯片的 Mac。

从 [Releases](https://github.com/HuanCheng65/Oru/releases/latest) 下载磁盘映像，打开后把 Oru 拖到“应用程序”。Oru 会自动检查更新，可以在设置里关掉。

Oru 不会自己变成默认打开程序，需要在“设置 › 格式”里选择。

## 构建

需要 Xcode 27、[Rust](https://rustup.rs) 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```sh
cd app
xcodegen generate
xcodebuild -project Oru.xcodeproj -scheme Oru -configuration Release -derivedDataPath build/DD build
```

第一次构建会下载 7-Zip 源码，核对校验和后编译。生成的 App 在 `app/build/DD/Build/Products/Release`。

| 文件夹 | |
|---|---|
| `app` | App、访达和快速查看扩展、引擎服务（Swift） |
| `core` | 压缩包引擎（Rust） |
| `vendor/7zip` | 7-Zip 库和调用它的 C 接口 |

引擎在单独的进程里运行，遇到会让它崩溃的压缩包，App 不会一起退出。

实现方式、已知限制和发布步骤见 [docs/NOTES.md](docs/NOTES.md)（英文）。

运行引擎的测试前，先构建一次 App，然后：

```sh
cd core
ARC_7Z_LIB="$PWD/../vendor/7zip/lib/lib7zarc.dylib" cargo test --release
```

## 许可证

Oru 使用 [Apache License 2.0](LICENSE)。`vendor/7zip` 里的代码使用 GNU LGPL 2.1 或更高版本。详见 [NOTICE](NOTICE)。

Oru 用到了 [7-Zip](https://www.7-zip.org)、[Sparkle](https://sparkle-project.org) 和许多 Rust 库，完整列表在 App 的“关于 Oru”里。
