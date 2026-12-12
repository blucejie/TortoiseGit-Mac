#!/usr/bin/env bash
# 构建并组装 TortoiseGitMac.app（内嵌 FinderSync 扩展），然后签名。
#
# 为什么不用 Xcode 工程：新增源文件无需改任何配置，构建完全脚本化。
# 代价是没有 Xcode 图形调试器——需要时可手工用 lldb attach。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

CONFIG="${1:-debug}"          # debug | release
BUILD_DIR="${ROOT}/build"
APP="${BUILD_DIR}/TortoiseGitMac.app"
APPEX="${APP}/Contents/PlugIns/TortoiseGitFinderExt.appex"

DEFAULT_IDENTITY="Developer ID Application: Suchen (Beijing) Technology Co., Ltd (Q22C5PBSYP)"
IDENTITY="${TG_SIGN_IDENTITY:-${DEFAULT_IDENTITY}}"

echo "==> 编译（${CONFIG}）"
# --disable-sandbox：SwiftPM 默认会用 sandbox-exec 包裹清单编译与插件执行，
# 在没有该权限的环境里会报 "sandbox-exec: sandbox_apply: Operation not permitted"。
SWIFT_FLAGS=(-c "${CONFIG}" --disable-sandbox)

swift build "${SWIFT_FLAGS[@]}" --product TortoiseGitMac
swift build "${SWIFT_FLAGS[@]}" --product TortoiseGitFinderExt
BIN_DIR="$(swift build "${SWIFT_FLAGS[@]}" --show-bin-path)"
echo "    产物目录: ${BIN_DIR}"

echo "==> 组装 bundle"
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources" "${APPEX}/Contents/MacOS"

cp "${BIN_DIR}/TortoiseGitMac" "${APP}/Contents/MacOS/TortoiseGitMac"
cp "${ROOT}/Config/App-Info.plist" "${APP}/Contents/Info.plist"
printf 'APPL????' > "${APP}/Contents/PkgInfo"

# App 图标（由 scripts/make-icon.swift 生成）。缺了就让构建继续，不至于因为图标挂掉整条流水线。
if [[ -f "${ROOT}/Resources/AppIcon.icns" ]]; then
  cp "${ROOT}/Resources/AppIcon.icns" "${APP}/Contents/Resources/AppIcon.icns"
else
  echo "    !! 缺少 Resources/AppIcon.icns，先跑 swift scripts/make-icon.swift"
fi

cp "${BIN_DIR}/TortoiseGitFinderExt" "${APPEX}/Contents/MacOS/TortoiseGitFinderExt"
cp "${ROOT}/Config/FinderExt-Info.plist" "${APPEX}/Contents/Info.plist"

# 本地化：.lproj 直接进各自 bundle 的 Contents/Resources。
# App 与 Finder 扩展是两个进程，Bundle.main 分别指向 .app 和 .appex，两边都要有一份。
# 不放 SwiftPM 资源包 —— 那会多出一层 bundle，签名和扩展读取都跟着复杂。
if compgen -G "${ROOT}/Resources/*.lproj" > /dev/null; then
  mkdir -p "${APPEX}/Contents/Resources"
  for lproj in "${ROOT}/Resources"/*.lproj; do
    [[ -d "$lproj" ]] || continue
    cp -R "$lproj" "${APP}/Contents/Resources/"
    cp -R "$lproj" "${APPEX}/Contents/Resources/"
  done
else
  echo "    !! 缺少 Resources/zh-Hans.lproj，界面会退回代码里的中文兜底文案"
fi

echo "==> 校验 Info.plist"
plutil -lint "${APP}/Contents/Info.plist" >/dev/null
plutil -lint "${APPEX}/Contents/Info.plist" >/dev/null

echo "==> 签名"
# 同名证书可能有两张（旧证书未清理），codesign 用名字会报 ambiguous，必须用 SHA-1 哈希。
resolve_identity_hash() {
  security find-identity -v -p codesigning 2>/dev/null \
    | grep -F "$1" \
    | head -1 \
    | sed -E 's/^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-F]{40}).*/\1/' || true
}

SIGN_TARGET="${TG_SIGN_IDENTITY:-}"
if [[ -z "${SIGN_TARGET}" ]]; then
  # 证书不在时不要让 set -e 直接中止：退回 ad-hoc，App 本身仍能跑（App Group 可能降级）
  SIGN_TARGET="$(resolve_identity_hash "${DEFAULT_IDENTITY}" || true)"
fi

if [[ -n "${SIGN_TARGET}" ]]; then
  # 两种构建都开 hardened runtime：Xcode 的 Developer ID 签名默认就是开的，
  # 之前 debug 不开，与正式产物不一致，排查扩展加载问题时多了一个变量。
  SIGN_ARGS=(--force --sign "${SIGN_TARGET}" --timestamp --options runtime)
  echo "    使用证书: ${SIGN_TARGET}"
else
  SIGN_ARGS=(--force --sign "-")
  echo "    !! 找不到证书，退回 ad-hoc 签名"
  echo "    !! ad-hoc 没有 Team ID，App Group 容器可能不可用（V2 会降级）"
fi

# 由内向外签，禁止 --deep
codesign "${SIGN_ARGS[@]}" \
  --entitlements "${ROOT}/Config/FinderExt.entitlements" \
  "${APPEX}"

codesign "${SIGN_ARGS[@]}" \
  --entitlements "${ROOT}/Config/App.entitlements" \
  "${APP}"

echo "==> 验证"
codesign --verify --deep --strict "${APP}" && echo "    签名验证通过"

echo "==> 注册到 LaunchServices（URL scheme 生效的前提）"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
[[ -x "${LSREGISTER}" ]] && "${LSREGISTER}" -f "${APP}"

echo "==> 完成: ${APP}"
