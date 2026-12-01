#!/usr/bin/env bash
# 逐层校验签名。禁止用 --deep 只看外层——appex 没签好是公证失败的头号原因。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${ROOT}/build/TortoiseGitMac.app"
APPEX="${APP}/Contents/PlugIns/TortoiseGitFinderExt.appex"

fail=0
check() {
  local target="$1"
  echo "── $target"
  if codesign --verify --strict --verbose=2 "$target" 2>&1 | sed 's/^/   /'; then
    echo "   验证通过"
  else
    echo "   !! 验证失败"
    fail=1
  fi
  echo "   签名信息:"
  codesign -dvv "$target" 2>&1 | grep -E "Identifier|TeamIdentifier|Authority|flags|Timestamp" | sed 's/^/     /' || true
  echo "   授权:"
  codesign -d --entitlements :- "$target" 2>/dev/null | grep -E "key|string|true|false" | sed 's/^/     /' || true
  echo
}

check "$APPEX"
check "$APP"

echo "── Gatekeeper 评估"
spctl -a -vvv -t exec "$APP" 2>&1 | sed 's/^/   /' || true

exit "$fail"
