#!/usr/bin/env bash
# 把 SwiftPM 的产物拼成 dist/Keyland.app（DESIGN §12）。
#
# 为什么非要有这个 .app：`UNUserNotificationCenter` 在没有 bundle identifier 的进程里连实例都给
# 不出来，所以裸二进制里到期提醒只能往 agent.log 打印。打包之后同一段代码就发真通知 —— 代码没变，
# 变的是它跑在哪儿。
#
# 签名默认 ad-hoc（`codesign -s -`）：够本地跑、够通知。Developer ID + 公证等有身份之后加：
#   Scripts/build-app.sh --identity "Developer ID Application: …"   然后 xcrun notarytool submit …
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
configuration=release
identity="-"
install=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug) configuration=debug; shift ;;
        --identity) identity="$2"; shift 2 ;;
        --install) install=1; shift ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) echo "不认识的参数：$1（--debug / --identity NAME / --install）" >&2; exit 2 ;;
    esac
done

bundle_id="com.keyland.app"
out_dir="$root/dist"
app="$out_dir/Keyland.app"

echo "==> swift build -c $configuration"
swift build -c "$configuration"
bin="$(swift build -c "$configuration" --show-bin-path)/keyland"

# 版本只有一处真值（`AgentRouter.version`），让二进制自己报，脚本里不抄第二份
version="$("$bin" version | awk '{print $2}')"
build="$(git -C "$root" rev-list --count HEAD 2>/dev/null || echo 0)"

echo "==> 拼 ${app}（keyland ${version}，build ${build}，签名 ${identity}）"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/keyland"
chmod 755 "$app/Contents/MacOS/keyland"

# LSUIElement：不占 Dock、不抢焦点，只在右上角活着。LSMinimumSystemVersion 跟 Package.swift 一致。
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleExecutable</key><string>keyland</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>CFBundleIdentifier</key><string>${bundle_id}</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>keyland</string>
	<key>CFBundleDisplayName</key><string>keyland</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>${version}</string>
	<key>CFBundleVersion</key><string>${build}</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>LSUIElement</key><true/>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSHumanReadableCopyright</key><string>MIT</string>
</dict>
</plist>
PLIST

# 图标来自设计稿 icons/（full = AppIcon，simple = 菜单栏那份单色的）。
# render-icon.swift 用 AppKit 自带的 SVG 解码画 PNG，不引第三方。
render="$root/Scripts/render-icon.swift"
iconset="$out_dir/keyland.iconset"
rm -rf "$iconset"; mkdir -p "$iconset"
for s in 16 32 128 256 512; do
    swift "$render" "$root/icons/icon-full.svg" "$iconset/icon_${s}x${s}.png" "$s" >/dev/null
    swift "$render" "$root/icons/icon-full.svg" "$iconset/icon_${s}x${s}@2x.png" "$((s * 2))" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
rm -rf "$iconset"
# 菜单栏那份是 template 图：只有 alpha 说了算，深浅色系统自己染。18pt = 36px @2x
swift "$render" "$root/icons/icon-simple.svg" "$app/Contents/Resources/MenuBarIcon.png" 36 --color "#000000" >/dev/null

codesign --force --sign "$identity" --timestamp=none "$app" >/dev/null 2>&1 ||
    codesign --force --sign "$identity" "$app"
codesign --verify --strict --verbose=1 "$app"
plutil -lint "$app/Contents/Info.plist" >/dev/null

# 注册进 LaunchServices。不注册的话通知中心根本不认这个 bundle id —— 实测 requestAuthorization
# 直接回「Notifications are not allowed for this application」，连授权框都不弹。
lsregister=/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister
[[ -x "$lsregister" ]] && "$lsregister" -f "$app"

printf '==> 好了：%s（%s）\n' "$app" "$(du -sh "$app" | cut -f1)"
echo "    跑起来：open '$app'          （双击也一样：没有参数就是起 agent + 菜单栏）"
echo "    装成开机启动："
echo "      keyland agent install --executable '$app/Contents/MacOS/keyland'"
if [[ "$identity" == "-" ]]; then
    echo "    现在是 ad-hoc 签名：能跑能发通知，但重编译一次 CDHash 就变，钥匙串会重新弹一次授权"
    echo "    （Developer ID 签名之后这条就没了，见 docs/security-model.md 末尾）"
fi

if [[ "$install" == 1 ]]; then
    dest="/Applications/Keyland.app"
    echo "==> 装到 $dest"
    rm -rf "$dest" 2>/dev/null || true
    ditto "$app" "$dest" || { echo "   写不进 /Applications，用 sudo 再来一次，或者直接把 dist/Keyland.app 拖进去"; exit 1; }
    [[ -x "$lsregister" ]] && "$lsregister" -f "$dest"
    echo "    装好：$dest"
fi
