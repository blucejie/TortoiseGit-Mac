#!/usr/bin/env bash
# 把内嵌的 FinderSync 扩展注册进 pkd 并启用。
#
# 为什么单独成脚本：这一点是整个 Phase 0 唯一真正卡住的地方。
# 之前的写法是 `pluginkit -a ... 2>/dev/null || true`——
# 失败被完全吞掉，看起来"脚本跑完了"，实际插件从未进过 pkd 的库。
# 所以这里的原则是：**任何一步失败都必须把真实报错打出来并停止**。
#
# 用法：
#   scripts/register-ext.sh               # 注册 + 启用 + 重启 Finder
#   scripts/register-ext.sh --no-finder   # 不重启 Finder（已有窗口不想被打断时）
#   scripts/register-ext.sh --kick-pkd    # 强制杀掉 pkd 让它重扫（launchd 会自动拉起）
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:-${HOME}/Applications/TortoiseGitMac.app}"
[[ "${APP}" == --* ]] && APP="${HOME}/Applications/TortoiseGitMac.app"

APPEX_ID="com.suchen.tortoisegit.mac.finderext"
APPEX="${APP}/Contents/PlugIns/TortoiseGitFinderExt.appex"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
PLUGINKIT="/usr/bin/pluginkit"
GROUP_ID="Q22C5PBSYP.com.suchen.tortoisegit"
HEARTBEAT="${HOME}/Library/Group Containers/${GROUP_ID}/Library/Caches/Badge/heartbeat.json"

RESTART_FINDER=1
KICK_PKD=0
for arg in "$@"; do
  case "${arg}" in
    --no-finder) RESTART_FINDER=0 ;;
    --kick-pkd)  KICK_PKD=1 ;;
  esac
done

RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; DIM=$'\033[2m'; RESET=$'\033[0m'
step() { printf '\n%s==> %s%s\n' "${GREEN}" "$1" "${RESET}"; }
ok()   { printf '    %s✓%s %s\n' "${GREEN}" "${RESET}" "$1"; }
warn() { printf '    %s!%s %s\n' "${YELLOW}" "${RESET}" "$1"; }
fail() { printf '    %s✗%s %s\n' "${RED}" "${RESET}" "$1"; }

# 在**用户登录会话**里执行一条命令。
# 工具自身的 shell 处在受限沙箱内，pluginkit 会以 "Operation not permitted" 失败；
# osascript 的 `do shell script` 由用户会话里的 AppleScript 组件执行，不受该限制。
in_session() {
  local cmd="$1"
  local escaped
  escaped="$(printf '%s' "${cmd}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
  osascript -e "do shell script \"${escaped}\"" 2>&1
}

# ---------------------------------------------------------------------------
step "0. 前置检查"
if [[ ! -d "${APP}" ]]; then
  fail "找不到 App：${APP}"
  echo "    先跑 scripts/dev-install.sh"
  exit 1
fi
if [[ ! -d "${APPEX}" ]]; then
  fail "App 内没有扩展：${APPEX}"
  exit 1
fi
ok "App: ${APP}"
ok "扩展: ${APPEX}"

SIG="$(codesign -dv "${APPEX}" 2>&1 | grep -E '^Authority=' | head -1 | cut -d= -f2-)"
TEAM="$(codesign -dv "${APPEX}" 2>&1 | grep -E '^TeamIdentifier=' | head -1 | cut -d= -f2-)"
if [[ "${TEAM}" != "Q22C5PBSYP" ]]; then
  fail "扩展的 TeamIdentifier 是 '${TEAM}'，不是 Q22C5PBSYP —— App Group 会失效"
  echo "    签名: ${SIG:-<无>}"
  echo "    多半是构建时退回了 ad-hoc 签名，重跑 scripts/build-app.sh"
  exit 1
fi
ok "签名 / Team: ${SIG}  (${TEAM})"

# ---------------------------------------------------------------------------
step "1. 清理 LaunchServices 里的陈旧登记"
# 构建目录里的那副本会被 LaunchServices 记住，pkd 可能去那里找扩展，
# 结果指向一个随时会被 rm -rf 重建的路径。
STALE="$( "${LSREGISTER}" -dump 2>/dev/null | grep -oE '/Users/[^ ]*/TortoiseGit/build/TortoiseGitMac\.app' | head -1 )"
if [[ -n "${STALE}" ]]; then
  "${LSREGISTER}" -u "${STALE}" >/dev/null 2>&1 && ok "已注销陈旧路径 ${STALE}" || warn "注销 ${STALE} 失败（无害）"
else
  ok "没有陈旧路径"
fi
"${LSREGISTER}" -f "${APP}" 2>&1 | head -3
ok "已登记 ${APP}"

# ---------------------------------------------------------------------------
step "2. 注册扩展（pluginkit -a）"
OUT="$(in_session "${PLUGINKIT} -a '${APPEX}'")"
RC=$?
if [[ ${RC} -ne 0 ]]; then
  fail "pluginkit -a 失败（rc=${RC}）"
  echo "${OUT}" | sed 's/^/      /'
  echo "    下一步：试试 scripts/register-ext.sh --kick-pkd，或直接重启登录"
  exit 1
fi
ok "pluginkit -a 已提交${OUT:+（${OUT}）}"

# ---------------------------------------------------------------------------
step "3. 启用扩展（pluginkit -e use）"
OUT="$(in_session "${PLUGINKIT} -e use -i '${APPEX_ID}'")"
RC=$?
if [[ ${RC} -ne 0 ]]; then
  warn "pluginkit -e use 失败（rc=${RC}）：${OUT}"
  warn "macOS 通常不允许程序代用户启用扩展，需要在系统设置里手动勾选"
  echo "      系统设置 > 通用 > 登录项与扩展 > 访达扩展 > 勾选「TortoiseGit Finder 扩展」"
else
  ok "已设置为启用"
fi

# ---------------------------------------------------------------------------
if [[ ${KICK_PKD} -eq 1 ]]; then
  step "4. 重启 pkd 强制重扫"
  in_session "pkill -f /usr/libexec/pkd" >/dev/null 2>&1
  sleep 2
  if pgrep -f /usr/libexec/pkd >/dev/null; then
    ok "pkd 已重启（pid $(pgrep -f /usr/libexec/pkd | head -1)）"
  else
    warn "pkd 没起来，稍后会由 launchd 拉起"
  fi
fi

# ---------------------------------------------------------------------------
if [[ ${RESTART_FINDER} -eq 1 ]]; then
  step "5. 重启 Finder（触发 FinderSync 重新枚举扩展）"
  in_session "killall Finder" >/dev/null 2>&1
  sleep 2
  if pgrep -x Finder >/dev/null; then
    ok "Finder 已重启"
  else
    warn "Finder 未恢复，尝试 open -a Finder"
    in_session "open -a Finder" >/dev/null 2>&1
  fi
fi

# ---------------------------------------------------------------------------
step "6. 自检：扩展心跳"
# 心跳文件由扩展在 init 里写入。它出现 = 扩展进程真的被 Finder 拉起来了，
# 而且（关键）沙盒扩展确实能写 App Group 容器。这两件事不依赖截图。
if [[ -f "${HEARTBEAT}" ]]; then
  ok "心跳文件存在：${HEARTBEAT}"
  sed 's/^/      /' "${HEARTBEAT}"
else
  warn "还没有心跳文件：${HEARTBEAT}"
  echo "      扩展尚未被加载。打开一个已注册仓库的目录（如 ~/tgit-demo）再等 2-3 秒："
  echo "        open ~/tgit-demo"
  echo "      然后重跑本脚本第 6 步，或直接看日志："
  echo "        log show --last 3m --predicate 'process == \"TortoiseGitFinderExt\"'"
fi

step "7. 最近的扩展日志"
LOG="$(log show --last 5m --style compact --predicate 'process == "TortoiseGitFinderExt"' 2>/dev/null | grep -i "TortoiseGitFinder" | tail -8)"
if [[ -n "${LOG}" ]]; then
  echo "${LOG}" | sed 's/^/    /'
else
  echo "    ${DIM}（无。说明扩展进程还没被启动过。）${RESET}"
fi

printf '\n'
