#!/bin/bash
# Build a folder of small sample archives for trying the app by hand.
# Usage: demo/make-demo.sh [output-folder]   (default: demo/out)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:-$HERE/out}"
Z="$HERE/../vendor/7zip/bin/7zz"
"$HERE/../vendor/7zip/fetch.sh"
rm -rf "$OUT"
mkdir -p "$OUT"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# 1. Like the prototype: folders, a nested archive, mixed files.
S="$WORK/作业"
mkdir -p "$S/参考论文" "$WORK/数据集"
head -c 210000 /dev/urandom > "$S/参考论文/Transformer 原论文.pdf"
head -c 680000 /dev/urandom > "$S/参考论文/课程讲义-第5讲.pdf"
printf '# 推荐阅读\n' > "$S/参考论文/推荐阅读清单.md"
head -c 48000 /dev/urandom > "$S/实验报告模板.docx"
head -c 212000 /dev/urandom > "$S/评分标准.pdf"
head -c 120000 /dev/urandom > "$S/封面.png"
printf '请在周五前提交。\n' > "$S/说明.txt"
printf 'id,label\n1,a\n' > "$WORK/数据集/train.csv"
printf 'id,label\n2,b\n' > "$WORK/数据集/test.csv"
(cd "$WORK/数据集" && zip -q -r "$S/数据集.zip" .)
(cd "$S" && zip -q -r "$OUT/第三次作业-资料包.zip" .)

# 2–4. Legacy file-name encodings, written byte-exact by the corpus tool.
python3 -I - "$OUT" "$HERE/../experiments/engine-eval/gen_corpus.py" <<'PY'
import importlib.util, sys
out, gen = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("gen", gen)
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)
def make(name, codec, names):
    g.write_zip(f"{out}/{name}", [dict(name=n.encode(codec), data=(n * 50).encode()) for n in names])
# Windows (GBK) names: detected with confidence, no prompt.
make("Windows打包的资料.zip", "gbk", ["新建文件夹/", "新建文件夹/报告_最终版.docx", "照片/2024年春节合影.jpg", "说明.txt"])
# One short name: too little to be sure, so the window offers 更改编码….
make("一个文件.zip", "gbk", ["报告.txt"])
# Japanese names, mostly images: opens in icon view.
make("插画素材.zip", "shift_jis", ["背景_夕焼け.png", "キャラ立ち絵_01.png", "キャラ立ち絵_02.png", "利用規約.txt"])
PY

# 5. Encrypted names: only the password view shows. Password: 1234
(cd "$S" && "$Z" a -bso0 -bsp0 -t7z -p1234 -mhe=on "$OUT/资料备份.7z" . >/dev/null)

# 6. An unfinished download.
head -c 300000 "$OUT/第三次作业-资料包.zip" > "$OUT/没下载完的.zip"

echo "Demo archives in $OUT"
ls -1 "$OUT"
