#!/usr/bin/env bash
# 造一个包含 TortoiseGit 全部可见状态的真实 git 仓库，用来验收角标。
#
# 关键点：这里的每一种状态都是**真的用 git 做出来的**，
# 不是按文件名硬编码的假数据。冲突是真 merge 冲突，子模块是真子模块。
#
#   scripts/make-demo-repo.sh [目标目录]
#
# 产出（默认 ~/tgit-demo-real）：
#   normal.txt      已跟踪、无改动        → 无角标
#   modified.txt    已跟踪、工作区有改动   → 已修改
#   deleted.txt     已跟踪、工作区已删除   → 已删除
#   added.txt       已 git add 的新文件    → 已添加
#   unversioned.txt 未跟踪                → 未跟踪
#   ignored.log     .gitignore 命中        → 已忽略
#   conflict.txt    真 merge 冲突          → 冲突
#   sub/            子模块内容有改动        → 子模块已变更
#   子目录/          内含修改               → 目录聚合（已修改）
set -euo pipefail

DEST="${1:-$HOME/tgit-demo-real}"
GIT="${GIT:-/usr/bin/git}"
export GIT_AUTHOR_NAME="TortoiseGit Demo"  GIT_AUTHOR_EMAIL="demo@example.com"
export GIT_COMMITTER_NAME="TortoiseGit Demo" GIT_COMMITTER_EMAIL="demo@example.com"

echo "==> 清理 $DEST"
rm -rf "$DEST"
mkdir -p "$DEST"
cd "$DEST"

echo "==> 初始化主仓库"
"$GIT" init -q -b main
"$GIT" config user.name "TortoiseGit Demo"
"$GIT" config user.email "demo@example.com"
"$GIT" config commit.gpgsign false

printf '原始内容\n' > normal.txt
printf '原始内容\n' > modified.txt
printf '原始内容\n' > deleted.txt
printf '原始内容\n' > conflict.txt
mkdir -p 子目录
printf '原始内容\n' > 子目录/child.txt
"$GIT" add -A
"$GIT" commit -q -m "初始提交"

echo "==> 子模块（先造一个源仓库）"
SRC="$DEST/.demo-submodule-src"
mkdir -p "$SRC"
"$GIT" -C "$SRC" init -q -b main
"$GIT" -C "$SRC" config user.name "TortoiseGit Demo"
"$GIT" -C "$SRC" config user.email "demo@example.com"
printf '子模块内容\n' > "$SRC/inside.txt"
"$GIT" -C "$SRC" add -A
"$GIT" -C "$SRC" commit -q -m "子模块初始提交"

# protocol.file.allow 必须放开，否则 git 拒绝用本地路径做 submodule
"$GIT" -c protocol.file.allow=always submodule add -q "$SRC" sub
"$GIT" commit -q -m "添加子模块"

echo "==> 制造工作区状态"
printf '改过的内容\n' >> modified.txt
rm -f deleted.txt
printf '新文件\n' > added.txt
"$GIT" add added.txt
printf '未跟踪的文件\n' > unversioned.txt
printf '*.log\n' > .gitignore
printf '这一行会被忽略\n' > ignored.log
printf '子目录里的改动\n' >> 子目录/child.txt

echo "==> 制造真冲突"
"$GIT" checkout -q -b feature
printf 'feature 版本\n' > conflict.txt
"$GIT" commit -q -am "feature 改动"
"$GIT" checkout -q main
printf 'main 版本\n' > conflict.txt
"$GIT" commit -q -am "main 改动"
set +e
"$GIT" merge feature >/dev/null 2>&1
set -e

echo "==> 改子模块内容（制造 external 状态）"
printf '子模块里又多了一行\n' >> sub/inside.txt

echo
echo "完成：$DEST"
echo
"$GIT" status --short | sed 's/^/  /'
echo
echo "下一步："
echo "  open \"$DEST\""
echo "  .build/debug/tgitctl index \"$DEST\""
