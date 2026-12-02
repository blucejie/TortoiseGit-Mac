#!/usr/bin/env bash
# 打包 dmg 并（可选）公证 + 装订。
#
# 为什么分成两步而不是一步到底：公证需要 Apple 开发者账号的凭据，
# 而 CI 或个人机器上不一定有。没凭据时照样能出可用的 dmg（未公证），
# 只是首次打开需要右键 → 打开，所以这里失败只警告不中止。
#
# 用法：
#   bash scripts/make-dmg.sh                 # 构建 release + 打 dmg
#   NOTARY_PROFILE=tgit-notary bash scripts/make-dmg.sh   # 顺带公证
#
# 公证凭据（二选一）：
#   xcrun notarytool store-credentials tgit-notary --apple-id <id> --team-id <team> --password <app 专用密码>
#   或直接给环境变量：NOTARY_APPLE_ID / NOTARY_TEAM_ID / NOTARY_PASSWORD
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

CONFIG="${1:-release}"
APP="${ROOT}/build/TortoiseGitMac.app"
DIST="${ROOT}/dist"
VOLUME_NAME="TortoiseGit Mac"
DMG="${DIST}/TortoiseGitMac.dmg"
# 版本号读源文件，不读已经组装好的 bundle：脚本开头读 bundle 会拿到上一次构建的旧版本
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${ROOT}/Config/App-Info.plist" 2>/dev/null || echo "0.0.0")"

echo "==> 构建 ${CONFIG}"
bash "${ROOT}/scripts/build-app.sh" "${CONFIG}"

if [[ ! -d "${APP}" ]]; then
  echo "!! 没有找到 ${APP}" >&2
  exit 1
fi

echo "==> 准备 dmg 内容"
STAGE="$(mktemp -d)"
trap 'rm -rf "${STAGE}"' EXIT
cp -R "${APP}" "${STAGE}/"
ln -s /Applications "${STAGE}/Applications"
cat > "${STAGE}/安装说明.txt" <<'TXT'
TortoiseGit Mac 安装步骤

1. 把 TortoiseGitMac 拖到 Applications 文件夹。
2. 首次打开后，进入：
   系统设置 → 通用 → 登录项与扩展 → 访达扩展
   勾选「TortoiseGit Finder 扩展」。
   macOS 不允许程序代用户启用扩展，这一步只能手动做。
3. 在 Finder 里打开一个 git 仓库，右键应出现「TortoiseGit」子菜单。

如果角标没有出现：
- 打开 App → 设置 → 诊断，点「写一次心跳」，检查扩展是否回写；
- iCloud 云盘 / Dropbox / OneDrive 这类 File Provider 目录，系统不允许第三方角标。
TXT

echo "==> 生成 dmg"
mkdir -p "${DIST}"
rm -f "${DMG}"

# 卷图标：先把内容写成可读写 dmg，挂载后塞 .VolumeIcon.icns 并打上自定义图标位，
# 再转成压缩的 UDZO。失败就退回"直接压缩"，不能因为一个装饰性步骤打不出包。
RW_DMG="${DIST}/TortoiseGitMac-rw.dmg"
ICNS="${ROOT}/Resources/AppIcon.icns"
mounted=""
if [[ -f "${ICNS}" ]]; then
  rm -f "${RW_DMG}"
  hdiutil create -volname "${VOLUME_NAME}" -srcfolder "${STAGE}" -ov -format UDRW "${RW_DMG}" >/dev/null
  mounted="$(hdiutil attach -nobrowse -readwrite "${RW_DMG}" | awk -F '\t' 'END {print $NF}')"
  if [[ -n "${mounted}" && -d "${mounted}" ]]; then
    cp "${ICNS}" "${mounted}/.VolumeIcon.icns"
    # 卷根目录的"自定义图标"位（kHasCustomIcon = 0x0400）在 macOS 14 上
    # SetFile -a C 会静默失败，直接写 FinderInfo 属性才生效。
    xattr -wx com.apple.FinderInfo \
      "0000000000000000040000000000000000000000000000000000000000000000" \
      "${mounted}" || echo "    !! 写入卷图标标志失败，卷图标会用默认样式"
    hdiutil detach "${mounted}" >/dev/null 2>&1 || hdiutil detach -force "${mounted}" >/dev/null 2>&1 || true
  else
    echo "    !! 挂载失败，跳过卷图标"
  fi
fi

if [[ -f "${RW_DMG}" ]]; then
  hdiutil convert "${RW_DMG}" -format UDZO -o "${DMG}" >/dev/null
  rm -f "${RW_DMG}"
else
  hdiutil create -volname "${VOLUME_NAME}" -srcfolder "${STAGE}" -ov -format UDZO "${DMG}" >/dev/null
fi

if [[ -n "${TG_SIGN_IDENTITY:-}" ]]; then
  echo "==> 给 dmg 签名"
  codesign --force --sign "${TG_SIGN_IDENTITY}" --timestamp "${DMG}"
fi

echo "==> 校验"
hdiutil verify "${DMG}" >/dev/null && echo "    dmg 结构正常"

# ---------- 公证 ----------
notarize() {
  local profile="${NOTARY_PROFILE:-}"
  if [[ -z "${profile}" && -n "${NOTARY_APPLE_ID:-}" && -n "${NOTARY_TEAM_ID:-}" && -n "${NOTARY_PASSWORD:-}" ]]; then
    echo "    使用环境变量里的凭据"
    xcrun notarytool submit "${DMG}" --wait \
      --apple-id "${NOTARY_APPLE_ID}" \
      --team-id "${NOTARY_TEAM_ID}" \
      --password "${NOTARY_PASSWORD}"
  elif [[ -n "${profile}" ]]; then
    echo "    使用钥匙串配置 ${profile}"
    xcrun notarytool submit "${DMG}" --wait --keychain-profile "${profile}"
  else
    echo "!! 没有公证凭据，跳过公证"
    echo "   配置方式：xcrun notarytool store-credentials tgit-notary --apple-id <id> --team-id <team> --password <专用密码>"
    echo "   然后：NOTARY_PROFILE=tgit-notary bash scripts/make-dmg.sh"
    return 0
  fi

  echo "==> 装订票据"
  xcrun stapler staple "${DMG}"
  echo "==> Gatekeeper 检查"
  spctl --assess --type open --context context:primary-signature -v "${DMG}" || true
}

notarize

echo
echo "完成：${DMG}"
echo "版本：${VERSION}"
ls -lh "${DMG}" | awk '{print "大小：" $5}'
