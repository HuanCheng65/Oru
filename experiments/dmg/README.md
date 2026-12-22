# DMG 技术实验

目的：在做“接管打开 DMG、保留开发者设计的窗口、一键安装”之前，确认挂载、读布局、许可协议、加密、隔离标记、签名和替换旧版这几件事在 macOS 26 上怎么做、会遇到什么。

测试机：Apple M4，macOS 27.2，APFS。日期：2026-12-22。

## 样本

- `plain.dmg` / `enc.dmg`：用 `hdiutil create -srcfolder` 打的 UDZO，里面是第 10 版的 Oru.app（开发者 ID 签名、已公证）和指向 /Applications 的链接；`enc.dmg` 加了 AES-128 密码。
- `sla.dmg`：`plain.dmg` 加上英文许可协议（`make_sla.py` 写资源，`hdiutil udifrez` 写入）。
- `q.dmg`：`plain.dmg` 加上 `com.apple.quarantine`。
- 带设计布局的真实安装包：Rectangle 2.0.6 的 `Rectangle2.0.6.dmg`（5,425,290 字节，SHA-256 `139cf4dc8ad8602ec942b72a10d0758b24619196246546bd3fb96f0299d6b8af`），来自 github.com/rxhanson/Rectangle/releases。没有放进仓库。

## 怎么复现

```sh
diskutil image attach --nobrowse --readOnly --mountPoint <dir> --plist <image>   # 挂载
python3 -I dsstore.py <dir>/.DS_Store                                             # 读布局
swiftc -O -o render_layout render_layout.swift && ./render_layout <dir> out.png   # 按布局画出窗口
hdiutil udifderez -xml <image>                                                    # 读许可协议资源
printf 'Y\n' | diskutil image attach --nobrowse --readOnly --mountPoint <dir> <sla 镜像>   # 同意后挂载
swiftc -O -o replace replace.swift && ./replace <装好的 .app> <新 .app>           # 替换旧版
diskutil eject <dir>                                                              # 推出
```

## 结论

| 项目 | 结果 | 对 App 的影响 |
|---|---|---|
| 挂载 | `diskutil image attach` 约 0.36 秒；`--nobrowse` 不在访达和桌面出现；`--mountPoint` 可以挂到自己的临时目录；`--plist` 给出设备和挂载点。`hdiutil attach` 在 macOS 26 上提示已过时 | 用 `diskutil image attach`，挂到窗口自己的临时目录，关窗口时推出 |
| 读布局 | 根目录 `.DS_Store` 的 `bwsp` 给窗口位置和大小（Rectangle：内容区 480×290，不显示工具栏和侧边栏），`icvp` 给图标大小（100）、字号（12）、标签位置、背景类型和背景图的别名（解析出 `/.background/background.png`），每个项的 `Iloc` 是图标中心相对内容区左上角的坐标（App 在 110,125，“应用程序”在 360,125）。按这些数画出的窗口和原安装包一致（`render_layout.swift`） | 自己解析 `.DS_Store`（Bud1 格式，`dsstore.py` 约 70 行，正式实现改写成 Swift）；背景图按原尺寸从左上角画；隐藏 `.background`、`.fseventsd`、`.DS_Store` 等。还没见过的：Retina 背景（多分辨率 TIFF、`@2x`）、纯色背景（`backgroundType` 1）、列表视图的 DMG、`.VolumeIcon.icns` |
| 许可协议 | `hdiutil imageinfo` 显示 `Software License Agreement: true`；`diskutil image attach` 会把协议打到标准输出，没人同意时取消、不挂载；`hdiutil udifderez -xml` 能单独读出 `LPic`/`STR#`/`TEXT`（或 `RTF `）资源；从标准输入给 `Y` 就挂上 | 先读出协议，用自己的卡片显示（按系统语言挑），同意后才挂载 |
| 加密 | `--stdinpass` 传密码；密码错误报 `Incorrect passphrase`，不挂载 | 用现有的密码卡片 |
| 隔离标记 | 带隔离标记的 DMG 挂载后，卷带 `quarantine` 挂载选项；卷里的文件本身没有隔离属性，但用 `ditto` 拷出后自动带上 `0083;00000000;;`（来源信息不保留）；Gatekeeper 评估照常 | 拷贝时不用自己加隔离标记，系统会加；不要绕过 |
| 签名 | `codesign --verify --deep --strict` 能检查；`spctl -a -t execute` 显示 `Notarized Developer ID` | 安装前检查签名，签名坏了就不装、说明原因 |
| 替换旧版 | 在旁边拷一份隐藏副本，再 `FileManager.replaceItemAt` 一步换掉，不留临时文件，签名和隔离标记都在 | 安装用这个办法；旧版正在运行时先问（产品文档的要求） |
| 权限 | 本机账户在 admin 组，/Applications 属 root:admin、组可写，替换自己装的 App 不用授权 | 用 .pkg 装、属 root 的旧版要授权；第一版先说明“需要在访达里手动替换”，或走 NSWorkspace 的授权接口，待定 |
| 推出 | 卷被占用时 `diskutil eject` 失败，并说出占用的进程（`Unmount was dissented by PID … (/usr/bin/tail)`）；关掉后推出正常 | 推出失败时说出是哪个程序在用 |

## 第二轮：把 DMG 当成压缩包读

| 项目 | 结果 | 对 App 的影响 |
|---|---|---|
| 不挂载直接读 | 7-Zip 的 Dmg 处理器只列出分区；用它标出的主分区（`kpidMainSubfile`）再按文件系统打开，APFS 和 HFS+ 都能列出文件、解压 | 引擎已这样做（53795e5）。扩展属性被 7-Zip 列成 `名字:属性` 的单独项，HFS+ 外面多一层以卷名命名的文件夹，还有 `.background`、`.fseventsd`、`[HFS+ Private Data]`、`.HFS+ Private Directory Data`（名字末尾带回车）等卷管理文件，都不显示 |
| “应用程序”替身 | 安装用的 DMG 都有指向 `/Applications` 的链接，引擎原来把整次解压当成不安全拒绝 | 只跳过指向 `/Applications` 本身的链接，其他指向包外的链接照旧拒绝（91467bc） |
| 加密 DMG | 7-Zip 不认识（文件以 `encrcdsa` 开头），报格式不支持；`diskutil image attach --stdinpass --noMount` 用密码解开、不挂载，得到属于本人账户、可读的设备（`/dev/rdiskNsM`，`content-hint` 为 `Apple_APFS` 或 `Apple_HFS`），引擎直接读这个设备，列表和普通 DMG 一样 | 认出 `encrcdsa` 就用密码卡片要密码，解开后读设备，关窗口时推出 |
| 许可协议 | 7-Zip 直接读 DMG 时不管许可协议 | 有协议的 DMG 打开时先显示协议，同意后才显示内容 |

## 第三轮：做进 App 时发现的

- 映像已经挂载时再挂一次，返回的是原来的挂载点，不是要求的那个：据此判断是不是别人挂的，别人的不推出。
- 加密 APFS 挂载后，引擎要读物理分区（`content-hint` 为 `Apple_APFS`），读卷设备会报 EINVAL。
- `/dev/rdisk…` 只接受整块对齐的读取，7-Zip 的 HFS+ 处理器不对齐，直接读会失败；接口层加了对齐的设备流。
- 引擎还开着设备时推出会失败，而且留下“已卸载、未断开”的磁盘：要先关引擎再推出。
- 加 `--plist` 后许可协议文字走标准错误；`Y` 要接在密码那一行后面。
- 加密映像里的协议原文用 `hdiutil udifderez -xml -stdinpass` 取（已标记弃用，但没有替代命令），得到的就是资源表，和不加密的一样解析。
- LZMA（ULMO）和 bzip2（UDBZ）压缩的 DMG，开头和 .xz、.bz2 文件一样，要靠末尾 512 字节的 `koly` 认出来。
- `WindowBounds` 的高度包含标题栏（22 或 28），背景图的高度才是内容区高度。

## 没做的

- `.pkg`：交给系统“安装器”打开（`NSWorkspace.open(_:withApplicationAt:)`），没有实测。
- 没有在真正的 /Applications 里安装过，替换都在临时文件夹里模拟。
- 旧版正在运行：用 `NSRunningApplication.runningApplications(withBundleIdentifier:)` 判断，没有实测。
