#!/usr/bin/env bash
# Swift のコードを組み立てて、agent-dashboard-mac/Agent Dashboard.app を作る。
# 署名は、その場かぎりの署名（ad-hoc）だけ。Apple の公証はしていない。
set -euo pipefail
KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$KIT_DIR/Agent Dashboard.app"
cd "$KIT_DIR"
swift build -c release --product AgentDashboardMac
BIN="$(swift build -c release --show-bin-path)/AgentDashboardMac"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/AgentDashboardMac"
cp "$KIT_DIR/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
# 初回のセットアップ画面の「台本を置く」が使う（Sources/DashboardCore/Onboarding.swift の scriptNames と合わせる）
mkdir -p "$APP/Contents/Resources/agent-scripts"
for f in notify.sh set-task.sh board.sh deliver.sh plan.sh tag.sh watch-pr.sh roadmap.sh device.sh; do
  cp "$KIT_DIR/scripts/agent-scripts/$f" "$APP/Contents/Resources/agent-scripts/$f"
done
# 公開用の手順と役割定義だけを入れる。個人設定や同じ場所の別ファイルは含めない。
copy_public_skills() {
  local name="$1" role
  shift
  local src="$KIT_DIR/Resources/public-skills/$name"
  local dest="$APP/Contents/Resources/public-skills/$name"
  [[ -d "$src" && ! -L "$KIT_DIR/Resources/public-skills" && ! -L "$src" && ! -L "$src/roles" ]] || exit 1
  [[ -f "$src/SKILL.md" && ! -L "$src/SKILL.md" ]] || exit 1
  mkdir -p "$dest/roles"
  cp "$src/SKILL.md" "$dest/SKILL.md"
  for role in "$@"; do
    [[ -f "$src/roles/$role.md" && ! -L "$src/roles/$role.md" ]] || exit 1
    cp "$src/roles/$role.md" "$dest/roles/$role.md"
  done
}
copy_public_skills dashboard-development pjm pdm dev review
copy_public_skills dashboard-murder-mystery pjm writer graphic gimmick debug
copy_public_skills dashboard-research analysis investigation review writer check
copy_public_skills dashboard-fix monitor fix review github
copy_public_skills dashboard-review analysis findings writer github
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Agent Dashboard</string>
  <key>CFBundleDisplayName</key><string>Agent Dashboard</string>
  <key>CFBundleIdentifier</key><string>local.agent-dashboard-mac</string>
  <key>CFBundleIconFile</key><string>AppIcon.icns</string>
  <key>CFBundleExecutable</key><string>AgentDashboardMac</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.3.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --deep --sign - "$APP"
echo "組み立てました: $APP"
