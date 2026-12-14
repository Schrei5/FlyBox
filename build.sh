#!/bin/zsh
set -euo pipefail
cd -- "$(dirname -- "$0")"
mkdir -p .build/module-cache
app="${FLYBOX_APP_OUTPUT:-$PWD/FlyBox.app}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build/FlyBox.iconset
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
 <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
 <key>CFBundleDisplayName</key><string>FlyBox</string>
 <key>CFBundleName</key><string>FlyBox</string>
 <key>CFBundleExecutable</key><string>AgentSwitcher</string>
 <key>CFBundleIdentifier</key><string>local.agentconsole.switcher</string>
 <key>CFBundleIconFile</key><string>FlyBox</string>
 <key>CFBundlePackageType</key><string>APPL</string>
 <key>CFBundleShortVersionString</key><string>0.4.23</string>
 <key>CFBundleVersion</key><string>29</string>
 <key>LSUIElement</key><true/>
 <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
xcrun swiftc -swift-version 5 -O -module-cache-path "$PWD/.build/module-cache" \
  Sources/main.swift Sources/WindowControl.swift Sources/Brand.swift Sources/FloatingIcon.swift Sources/GroupWorkflow.swift Sources/WorkflowJournal.swift Sources/DSHGroupTransport.swift Sources/GroupHub.swift Sources/GeminiConnections.swift Sources/Settings.swift Sources/GroupSmoke.swift Sources/FlyBoxBridge.swift Sources/BridgeSmoke.swift -o "$app/Contents/MacOS/AgentSwitcher"
xcrun swiftc -swift-version 5 -O -module-cache-path "$PWD/.build/module-cache" Sources/Icon.swift Sources/Brand.swift -o .build/icon-generator
.build/icon-generator .build/FlyBox.iconset
/usr/bin/iconutil -c icns .build/FlyBox.iconset -o "$app/Contents/Resources/FlyBox.icns"
mkdir -p "$app/Contents/Resources/Integrations"
cp Integrations/AGENT_CONNECT.md Integrations/flybox_bridge.py "$app/Contents/Resources/Integrations/"
mkdir -p "$app/Contents/Resources/Integrations/dsh-desktop" "$app/Contents/Resources/Integrations/gemini-cli" "$app/Contents/Resources/Integrations/chatgpt-cli"
cp Integrations/gemini-cli/worker.py Integrations/gemini-cli/acp.py "$app/Contents/Resources/Integrations/gemini-cli/"
cp Integrations/chatgpt-cli/worker.py "$app/Contents/Resources/Integrations/chatgpt-cli/"
cp Integrations/dsh-desktop/connector.mjs "$app/Contents/Resources/Integrations/dsh-desktop/"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
"$app/Contents/MacOS/AgentSwitcher" --probe
