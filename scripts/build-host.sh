#!/bin/bash
# Builds the Mac host (Sources/StupidAgentHost) and signs it into a bundle with the host's development profile, so it
# can read the accounts, servers and secrets the iPhone syncs through iCloud Keychain. The profile must provision this
# Mac (see docs/IMPLEMENTATION.md § The agent on a Mac).
#
#   scripts/build-host.sh [output folder]   # default .build/host; prints the executable's path
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-.build/host}"
app_id="6JKMV57Y77.net.stupidtech.StupidAgent.host"

profile=""
for candidate in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/*.provisionprofile; do
  [ -e "$candidate" ] || continue
  id=$(security cms -D -i "$candidate" 2>/dev/null | plutil -extract Entitlements.com\\.apple\\.application-identifier raw -o - - 2>/dev/null || true)
  [ "$id" = "$app_id" ] && profile="$candidate"
done
[ -n "$profile" ] || { echo "No provisioning profile for $app_id in ~/Library/Developer/Xcode/UserData/Provisioning Profiles" >&2; exit 1; }

# The signing identity is the profile's certificate.
identity=$(security cms -D -i "$profile" | python3 -I -c '
import hashlib, plistlib, sys
print(hashlib.sha1(plistlib.loads(sys.stdin.buffer.read())["DeveloperCertificates"][0]).hexdigest().upper())')
security find-identity -v -p codesigning | grep -q "$identity" || { echo "The profile's certificate ($identity) isn't in the Keychain" >&2; exit 1; }

swift build -c release --product StupidAgentHost >&2

bundle="$out/stupid agent host.app"
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/StupidAgentHost" "$bundle/Contents/MacOS/stupid-agent-host"
cp "$profile" "$bundle/Contents/embedded.provisionprofile"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>net.stupidtech.StupidAgent.host</string>
	<key>CFBundleExecutable</key><string>stupid-agent-host</string>
	<key>CFBundleName</key><string>stupid agent host</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>LSMinimumSystemVersion</key><string>15.0</string>
	<key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign "$identity" --entitlements Host.entitlements --options runtime "$bundle" >&2
echo "$bundle/Contents/MacOS/stupid-agent-host"
