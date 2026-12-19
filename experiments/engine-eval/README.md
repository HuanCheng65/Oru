# 压缩引擎选型实验

目的：在动手做 App 之前，用同一组样本比较候选引擎，决定解压/压缩的技术底座。

测试机：Apple M4（10 核），16 GB 内存，macOS 27.2，APFS。日期：2026-12-20。

## 候选

| 引擎 | 版本 | 接入方式 | 许可 |
|---|---|---|---|
| libarchive | 3.8.4（Homebrew） | C API（`probes/la_probe.c`） | BSD-2 |
| 7-Zip 官方构建 | 26.06 | `7zz` 命令行 | LGPL-2.1 + unRAR 限制 |
| XADMaster（unar/lsar） | 1.10.8 | 命令行 | LGPL-2.1+ |
| Rust：`zip` 9.10 + `sevenz-rust2` 0.28 | — | `probes/rs_probe` | MIT / Apache-2.0 |
| Apple `ditto` | 系统自带 | 命令行，作基线 | — |

Homebrew 的 `sevenzip` 编译时去掉了 RAR 解码器（`Unsupported Method`），所以 7-Zip 用的是官方构建，见 `vendor/7zip/fetch.sh`。

## 怎么复现

```sh
python3 -I gen_corpus.py <corpus> <libarchive源码>/libarchive/test   # 生成语料（~3 GB）
xcrun --sdk macosx clang -O2 -o build/la_probe probes/la_probe.c \
  -I/opt/homebrew/opt/libarchive/include -L/opt/homebrew/opt/libarchive/lib -larchive
(cd probes/rs_probe && cargo build --release)
SZ=<官方7zz> ./matrix.sh <corpus>   > results/format_matrix.tsv
python3 -I bench.py <corpus> <官方7zz> > results/bench.tsv
```

语料：`enc/` 用最小 ZIP 写入器精确控制文件名字节、UTF-8 标志和 0x7075 扩展字段；`fmt/` 每种格式特性一个样本，RAR 来自 libarchive 测试集（无法自行生成 RAR）；`perf/` 是 macOS SDK（32,324 个小文件，729 MB）和 1 GiB 单文件（拼接的 dylib）。

注意：plain `cc` 在这台机器上链接失败（命令行工具的 SDK 与链接器版本不一致），C 代码要用 `xcrun --sdk macosx clang` 编译。

## 结论

1. **没有一个引擎能覆盖全部需求。** 7-Zip 格式最全，但在 macOS 上无法解码没有 UTF-8 标志的中日文件名（`-mcp` 无效），命令行也拿不到原始字节；libarchive 不支持加密 7z/RAR、Deflate64，压缩和解压都是单线程；XADMaster 编码识别最好，但列大包慢（3.2 万条 2.1 秒），也不支持 zstd。
2. **瓶颈在写盘，不在解码。** 3.2 万个小文件解码到空设备只要 0.3–1.4 秒，写进 APFS 要 2.4–6.9 秒（第二轮，见“落地后的实测”）。所以底座的关键是能不能自己控制写盘流程。
3. **选型：ZIP 自己掌控（Rust `zip` crate + 自写编码探测和写盘），7z/RAR 交给 7-Zip，tar.* 用 Rust `tar` crate。** 按格式路由，不做失败后换引擎重试。

## 文件名编码（`enc/`）

| 样本 | libarchive | 7zz | lsar | Rust `zip` |
|---|---|---|---|---|
| GBK/Big5/SJIS，无标志 | 原始字节；`hdrcharset` 按包指定可解对 | 乱码，`-mcp` 无效 | 自动识别正确 | 原始字节（`name_raw`），默认按 CP437 解 |
| GBK + 0x7075 | 采用 0x7075 | 正确 | 正确 | 采用 0x7075 |
| 单个短 GBK 名 | — | — | 误判为 windows-1252，置信度 0.5 | — |
| CP437 | — | — | 误判 | — |

libarchive 在 macOS 上把 SJIS 名转成 NFD（「ダ」→「タ」+ U+3099），需要统一归一化为 NFC。

## 格式覆盖（`results/format_matrix.tsv`）

各引擎完整解码每个样本。主要的失败：

- libarchive：Deflate64、加密 7z（数据或文件头）、全部加密 RAR。加密 RAR4 报的是 `Invalid PPMd sequence`，不说是加密。
- 7zz：tar.lz4；RAR 测试件中 `d.txt` 使用第二个密码，单一密码下失败属预期。
- XAD：tar.zst、tar.lz4。
- Rust：多盘 ZIP、`.7z.001` 分卷（本实验未接入）。
- ditto：除 Deflate 和 Zip64 外几乎全部（bzip2、LZMA、PPMd、加密、分卷）。

## 性能（`results/bench.tsv`，3 次中位数）

注意：这是第一轮。其中“解压到磁盘”两行作废，见下一节的更正；其余几行只有“压缩为 zip”重测过（7zz 从 7.41 变成 6.11 秒），其他没有重测，绝对值仅供参考。

| 场景 | 结果（秒） |
|---|---|
| 列目录，3.2 万条 zip | Rust 0.14 · 7zz 0.21 · libarchive 0.57 · XAD 2.07 |
| 解码到空设备，小文件 zip | Rust 10 线程 0.32 · libarchive 1.37 · Rust 单线程 1.57 · 7zz 3.10 |
| 解码到空设备，1 GiB 7z | 7zz 多线程 2.68 · Rust 3.30 · libarchive 15.8 |
| 解压到磁盘，小文件 zip | 7zz 9.99 · libarchive 11.8 · XAD 12.8 · Rust `par_extract` 16.3 · ditto 17.0 |
| 解压到磁盘，1 GiB zip | ditto 1.30 · libarchive 2.14 · Rust 3.71 · XAD 3.92 · 7zz 5.28 |
| 取出单个文件，小文件 zip | 7zz 0.047 · Rust 0.052 · libarchive 0.126 · XAD 0.486 |
| 取出单个文件，固实 7z | 7zz 0.348 · libarchive 0.780 |
| 压缩小文件为 zip | 7zz 多线程 7.41（143.0 MB）· Info-ZIP 14.1 · libarchive 23.9 · ditto 24.2 |
| 压缩小文件为 7z | 7zz 多线程 34.0（53.3 MB）· libarchive 140（58.1 MB） |

1 GiB 单文件的几组压缩没有跑完（标 `NOT RUN`）：libarchive 单线程压 7z 预计要几十分钟，为了不和后续编译抢 CPU 而中止。

Rust 单线程解 7z（3.30 秒）比 7zz 单线程（14.9 秒）快很多，原因未查明（可能 `sevenz-rust2` 内部按块并行），结论不依赖这个数字。

## 落地后的实测（同一套 `bench.py`，同一轮）

把 App 的引擎（`core/examples/arc.rs`，与 App 走同一个接口）加进 `bench.py` 后，重跑两组解压到磁盘：

| 场景 | arccore（App 引擎） | libarchive | 7zz | XAD | ditto |
|---|---|---|---|---|---|
| 解压小文件 zip（3.2 万个） | **2.43** | 4.44 | 4.70 | 4.98 | 6.90 |
| 解压 1 GiB 单文件 zip | 2.51 | 1.42 | 3.54 | 1.69 | **1.41** |

压缩同一批 3.2 万个小文件为 zip（同一轮）：

| arccore | 7zz 多线程 | Info-ZIP | libarchive | ditto |
|---|---|---|---|---|
| **2.98 秒**（144.1 MB） | 6.11（143.0 MB） | 13.9（145.8 MB） | 23.5（146.7 MB） | 24.1（163.0 MB） |

结果在 `results/bench_app_engine.tsv`。

**更正：** 这一轮里所有引擎都比第一轮的“解压到磁盘”快得多（ditto 17.0 → 6.9 秒，7zz 10.0 → 4.7 秒），连相对顺序也变了（第一轮 7zz 快于 libarchive，这一轮反过来；ditto 和 Rust `par_extract` 也互换了位置）。原因没有查实，我怀疑是第一轮时 Spotlight 正在给刚生成的语料建索引。所以第一轮写盘那两行只能作废，以这一轮为准。

单个大文件比 ditto 和 libarchive 慢，原因是 deflate 解码是单线程的，而且没有用最快的解码库。以后可以换成 zlib-ng 或 libdeflate。

## 许可

- 7-Zip：LGPL-2.1，RAR 部分附 unRAR 限制（不得用于开发 RAR 压缩器）。二进制分发必须附带 `License.txt`。以独立程序调用或动态链接都不影响本项目代码的许可。
- 只有 RarLab 自己的工具能创建 RAR，本项目只解压 RAR。
