#!/usr/bin/env bash
# 开发期一键安装：构建 → 拷到 ~/Applications → 注册并启用 Finder 扩展 → 自检。
#
# 设计原则：**不吞任何错误**。
# 之前这里写的是 `pluginkit ... 2>/dev/null || true`，结果注册静默失败、
# 扩展从未进过 pkd，而脚本一路"成功"退出，排查了很久。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-debug}"
[[ "${CONFIG}" == --* ]] && CONFIG="debug"
APP_SRC="${ROOT}/build/TortoiseGitMac.app"
APP_DST="${HOME}/Applications/TortoiseGitMac.app"

bash "${ROOT}/scripts/build-app.sh" "${CONFIG}"

echo
echo "==> 停掉正在运行的实例"
# 先正常退出，失败才强杀。|| true 在这里是可接受的：不退出也无所谓，下一步会覆盖文件。
osascript -e 'tell application "TortoiseGitMac" to quit' >/dev/null 2>&1 || true
pkill -f "TortoiseGitMac.app/Contents/MacOS/TortoiseGitMac" 2>/dev/null || true
pkill -f "TortoiseGitFinderExt" 2>/dev/null || true
sleep 1

echo "==> 安装到 ${APP_DST}"
mkdir -p "${HOME}/Applications"
rm -rf "${APP_DST}"
ditto "${APP_SRC}" "${APP_DST}"
echo "    已安装"

# 注册 / 启用 / 重启 Finder / 打印心跳，全部交给 register-ext.sh。
# 它是唯一持有"扩展到底注册成功没有"这个答案的地方，不在这里重复实现。
bash "${ROOT}/scripts/register-ext.sh" "${APP_DST}"

echo
echo "==> 启动主 App"
open "${APP_DST}"
sleep 2

cat <<'EOF'

后续步骤（只有第 1 条需要人工）：
  1) 若「系统设置 > 通用 > 登录项与扩展 > 访达扩展」里还没勾选
     「TortoiseGit Finder 扩展」，请手动勾上——macOS 不允许程序代用户启用。
  2) 打开演示目录让 Finder 去问扩展要角标：
       open ~/tgit-demo
  3) 确认扩展真的活了：
       cat "$HOME/Library/Group Containers/Q22C5PBSYP.com.suchen.tortoisegit/Library/Caches/Badge/heartbeat.json"
       log show --last 3m --predicate 'process == "TortoiseGitFinderExt"'
EOF
