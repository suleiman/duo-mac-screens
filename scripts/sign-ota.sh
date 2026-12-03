#!/usr/bin/env bash
# Signs the built Foldside.app with a development certificate and provisioning profile and
# lays out an over-the-air install site: Foldside.ipa, manifest.plist and index.html.
#
#   scripts/sign-ota.sh <path/to/Foldside.app> <site-dir> <base-url>
#
# Needs (from repository secrets):
#   IOS_CERT_P12_BASE64   development certificate + private key, PKCS#12, base64
#   IOS_CERT_PASSWORD     password of that .p12
#   IOS_PROFILE_BASE64    development provisioning profile that lists the devices, base64
set -euo pipefail

APP_SRC="$1"
mkdir -p "$2"
SITE="$(cd "$2" && pwd)"   # absolute: the zip below runs from inside $WORK
BASE_URL="${3%/}"
WORK="${RUNNER_TEMP:-/tmp}/ota-sign"
rm -rf "$WORK" && mkdir -p "$WORK" "$SITE"

# --- Keychain with the signing identity -------------------------------------------------
KEYCHAIN="$WORK/sign.keychain-db"
KEYCHAIN_PASS="$(openssl rand -hex 16)"
security create-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN"
security set-keychain-settings -lut 3600 "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN"
printf '%s' "$IOS_CERT_P12_BASE64" | base64 --decode > "$WORK/cert.p12"
security import "$WORK/cert.p12" -k "$KEYCHAIN" -P "$IOS_CERT_PASSWORD" -T /usr/bin/codesign -f pkcs12
# Apple's intermediate, so codesign can build the chain.
curl -fsSL https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer -o "$WORK/wwdr.cer"
security import "$WORK/wwdr.cer" -k "$KEYCHAIN" || true
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASS" "$KEYCHAIN" > /dev/null
security list-keychains -d user -s "$KEYCHAIN" $(security list-keychains -d user | tr -d '"')
IDENTITY="$(security find-identity -v -p codesigning "$KEYCHAIN" | awk 'NR==1 {print $2}')"
[ -n "$IDENTITY" ] || { echo "No signing identity found in the .p12"; exit 1; }
echo "Signing identity: $(security find-identity -v -p codesigning "$KEYCHAIN" | sed -n 1p | sed 's/.*"\(.*\)"/\1/')"

# --- Provisioning profile ---------------------------------------------------------------
printf '%s' "$IOS_PROFILE_BASE64" | base64 --decode > "$WORK/profile.mobileprovision"
security cms -D -i "$WORK/profile.mobileprovision" > "$WORK/profile.plist"
pb() { /usr/libexec/PlistBuddy -c "Print :$1" "$WORK/profile.plist" 2>/dev/null; }
TEAM="$(pb TeamIdentifier:0)"
APP_ID="$(pb Entitlements:application-identifier)"
BUNDLE_ID="${APP_ID#"$TEAM".}"
if [[ "$BUNDLE_ID" == *"*"* ]]; then
  BUNDLE_ID="com.foldside.app"
fi
echo "Profile: $(pb Name), team $TEAM, bundle id $BUNDLE_ID, expires $(pb ExpirationDate)"
echo "Devices in profile: $(/usr/libexec/PlistBuddy -c 'Print :ProvisionedDevices' "$WORK/profile.plist" 2>/dev/null | grep -c -- '-' || true)"

plutil -extract Entitlements xml1 -o "$WORK/entitlements.plist" "$WORK/profile.plist"
/usr/libexec/PlistBuddy -c "Set :application-identifier $TEAM.$BUNDLE_ID" "$WORK/entitlements.plist"
# Wildcard keychain groups and similar are fine to keep; nothing else in the app needs entitlements.

# --- Sign -------------------------------------------------------------------------------
mkdir -p "$WORK/Payload"
cp -R "$APP_SRC" "$WORK/Payload/Foldside.app"
APP="$WORK/Payload/Foldside.app"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$APP/Info.plist"
cp "$WORK/profile.mobileprovision" "$APP/embedded.mobileprovision"
find "$APP" -name "_CodeSignature" -type d -prune -exec rm -rf {} +
codesign --force --sign "$IDENTITY" --keychain "$KEYCHAIN" --entitlements "$WORK/entitlements.plist" \
  --timestamp=none --generate-entitlement-der "$APP"
codesign --verify --deep --strict "$APP"
(cd "$WORK" && zip -qry "$SITE/Foldside.ipa" Payload)

# --- Install site -----------------------------------------------------------------------
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Info.plist")"
SHA="${GITHUB_SHA:-local}"
STAMP="$(date -u '+%Y-%m-%d %H:%M UTC')"

cat > "$SITE/manifest.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>items</key>
  <array>
    <dict>
      <key>assets</key>
      <array>
        <dict>
          <key>kind</key><string>software-package</string>
          <key>url</key><string>$BASE_URL/Foldside.ipa?v=${SHA:0:7}</string>
        </dict>
      </array>
      <key>metadata</key>
      <dict>
        <key>bundle-identifier</key><string>$BUNDLE_ID</string>
        <key>bundle-version</key><string>$VERSION</string>
        <key>kind</key><string>software</string>
        <key>title</key><string>Foldside $VERSION</string>
      </dict>
    </dict>
  </array>
</dict>
</plist>
EOF

MANIFEST_URL="$BASE_URL/manifest.plist?v=${SHA:0:7}"
cat > "$SITE/index.html" <<EOF
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Install Foldside</title>
<style>
  :root { color-scheme: light dark; --bg: #f4f4f5; --fg: #18181b; --muted: #71717a; --card: #ffffff; --accent: #0a84ff; }
  @media (prefers-color-scheme: dark) { :root { --bg: #0b0b0d; --fg: #f4f4f5; --muted: #a1a1aa; --card: #18181b; } }
  body { margin: 0; font: 17px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; background: var(--bg); color: var(--fg); }
  main { max-width: 440px; margin: 0 auto; padding: 48px 16px; }
  .card { background: var(--card); border-radius: 20px; padding: 28px 22px; text-align: center; }
  h1 { font-size: 26px; margin: 0 0 6px; }
  p { color: var(--muted); margin: 6px 0; }
  a.button { display: block; margin: 22px 0 8px; padding: 15px; border-radius: 14px; background: var(--accent); color: #fff; font-weight: 600; text-decoration: none; }
  small { color: var(--muted); }
</style>
</head>
<body>
<main>
  <div class="card">
    <h1>Foldside $VERSION</h1>
    <p>Build $BUILD · ${SHA:0:7} · $STAMP</p>
    <a class="button" href="itms-services://?action=download-manifest&amp;url=$MANIFEST_URL">Install on this iPhone</a>
    <small>Open this page in Safari on a device listed in the provisioning profile.</small>
  </div>
</main>
</body>
</html>
EOF

security delete-keychain "$KEYCHAIN" || true
rm -f "$WORK/cert.p12"
ls -l "$SITE"
