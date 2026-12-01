#!/usr/bin/env bash
# 环境自检。出问题时先跑这个，比猜快。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APPEX_ID="com.suchen.tortoisegit.mac.finderext"
GROUP_ID="Q22C5PBSYP.com.suchen.tortoisegit"
GROUP_DIR="${HOME}/Library/Group Containers/${GROUP_ID}"

ok()   { printf "  \033[32m✓\033[0m %s\n" "$1"; }
warn() { printf "  \033[33m!\033[0m %s\n" "$1"; }
bad()  { printf "  \033[31m✗\033[0m %s\n" "$1"; }

echo "── 系统"
echo "  macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)) / $(uname -m)"

echo "── 工具链"
command -v xcodebuild >/dev/null && ok "xcodebuild $(xcodebuild -version 2>/dev/null | head -1)" || bad "缺 xcodebuild"
command -v swift      >/dev/null && ok "swift $(swift --version 2>/dev/null | head -1)" || bad "缺 swift"
command -v xcodegen   >/dev/null && ok "xcodegen $(xcodegen --version 2>/dev/null | tail -1)" || warn "缺 xcodegen（brew install xcodegen）"

echo "── git"
if [[ -x /opt/homebrew/bin/git ]]; then
  ok "Homebrew git $(/opt/homebrew/bin/git --version)"
elif [[ -x /usr/bin/git ]]; then
  ok "系统 git $(/usr/bin/git --version)"
else
  bad "找不到 git"
fi
if command -v git-lfs >/dev/null 2>&1; then ok "git-lfs $(git-lfs version)"; else warn "缺 git-lfs（Phase 3 才需要）"; fi

echo "── ssh-agent"
if [[ -n "${SSH_AUTH_SOCK:-}" ]]; then
  ok "SSH_AUTH_SOCK=${SSH_AUTH_SOCK}"
else
  warn "SSH_AUTH_SOCK 未设置（GUI 进程里常见，push/pull 可能失败）"
fi

echo "── 签名身份"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "Developer ID Application: Suchen"; then
  ok "Developer ID Application (Q22C5PBSYP)"
else
  bad "找不到 Developer ID 证书"
fi

echo "── App Group 容器"
if [[ -d "${GROUP_DIR}" ]]; then
  ok "${GROUP_DIR}"
  if [[ -w "${GROUP_DIR}" ]]; then
    ok "可写"
  else
    warn "不可写（macOS 15+ 的容器保护可能生效，需走 Application Scripts 降级通道）"
  fi
else
  warn "容器还不存在（首次运行 App 后创建）"
fi

echo "── Finder 扩展"
if pluginkit -m -v -i "${APPEX_ID}" 2>/dev/null | grep -q .; then
  local_state="$(pluginkit -m -v -i "${APPEX_ID}" 2>/dev/null | head -1)"
  [[ "${local_state}" == +* ]] && ok "已启用: ${local_state}" || warn "已注册但未启用: ${local_state}"
else
  bad "未注册。运行 scripts/dev-install.sh"
fi
if pgrep -f "TortoiseGitFinderExt" >/dev/null 2>&1; then
  ok "扩展进程在跑 (pid $(pgrep -f TortoiseGitFinderExt | head -1))"
else
  warn "扩展进程没在跑（打开一个受监控目录后会拉起）"
fi

echo "── 工程"
[[ -d "${ROOT}/TortoiseGitMac.xcodeproj" ]] && ok "TortoiseGitMac.xcodeproj 已生成" || warn "工程未生成，先跑 scripts/gen-project.sh"
[[ -d "${ROOT}/build/dd/Build/Products/Debug/TortoiseGitMac.app" ]] && ok "Debug 产物存在" || warn "还没有构建产物"
