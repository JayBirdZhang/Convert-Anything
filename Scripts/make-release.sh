#!/bin/bash
# Builds a release of Convert Anything for GitHub: a universal (Apple Silicon + Intel) app as a
# drag-to-install disk image for people to download, the same app zipped for Sparkle, and the
# appcast.xml that tells installed copies about the zip (Sparkle reads it from the latest release).
#
#   ./Scripts/make-release.sh notes.html
#
# notes.html is a short HTML fragment (e.g. a <ul>) shown in the update window. The version comes from
# MARKETING_VERSION / CURRENT_PROJECT_VERSION in the Xcode project; bump both before running.
# Signing uses the private key that `generate_keys --account convert-anything` saved in your keychain.
# Output goes to build/release/: Convert-Anything.dmg, Convert-Anything.zip and appcast.xml. It also
# redraws the README badges in docs/ with the new version; commit those with the version bump.
#
# Code signing: Release builds are signed with a self-signed certificate called "Convert Anything
# Signing" (login keychain), not ad hoc. Its leaf hash becomes the app's designated requirement, so
# macOS keeps the folder / Automation / Speech permissions across updates. Gatekeeper still treats the
# app as unidentified (first open needs Open Anyway); Sparkle's EdDSA signing is separate.
# The identity was created once; a backup lives OUTSIDE the repo at ~/Convert Anything signing/
# "Convert Anything Signing.p12" (password: login keychain item "Convert Anything signing backup").
# New Mac or lost keychain: import the .p12, then allow codesign to use the key without prompts:
#   security import "Convert Anything Signing.p12" -k ~/Library/Keychains/login.keychain-db -P <password> -T /usr/bin/codesign
#   security set-key-partition-list -S apple-tool:,apple:,codesign: -s -l "Convert Anything Signing" ~/Library/Keychains/login.keychain-db
# Trusting the certificate is NOT needed. If the identity is ever lost for good, the next release gets a
# new one and every user sees each permission prompt once more.
# Attach all three to a GitHub release tagged v<version>, e.g.  gh release create v1.3 build/release/* --notes-file notes.md
set -euo pipefail

cd "$(dirname "$0")/.."
NOTES=${1:?usage: make-release.sh notes.html}
REPO=JayBirdZhang/convert-anything
OUT=build/release
DERIVED=build/derived
IDENTITY="Convert Anything Signing"

if ! security find-certificate -c "$IDENTITY" >/dev/null 2>&1 || ! security find-identity -p codesigning | grep -q "\"$IDENTITY\""; then
    echo "error: code-signing identity \"$IDENTITY\" is not in your keychain." >&2
    echo "Restore it from ~/Convert Anything signing/\"Convert Anything Signing.p12\" (password is in the login keychain item" >&2
    echo "\"Convert Anything signing backup\"); see the comments at the top of this script for the two security commands." >&2
    echo "Do not create a new certificate: a different one makes every user re-grant permissions." >&2
    exit 1
fi

# A clean build: files from removed features (like an old Metadata.appintents) otherwise stay in the app.
rm -rf "$DERIVED/Build/Products" "$DERIVED/Build/Intermediates.noindex"
xcodebuild -project "Convert Anything.xcodeproj" -scheme "Convert Anything" -configuration Release \
    -derivedDataPath "$DERIVED" ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build -quiet

APP="$DERIVED/Build/Products/Release/Convert Anything.app"
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
VERSION=$(plist CFBundleShortVersionString)
BUILD=$(plist CFBundleVersion)
MIN_MACOS=$(plist LSMinimumSystemVersion)

rm -rf "$OUT" && mkdir -p "$OUT"
# No extended attributes or resource forks: they'd come out as stray ._ files and break the signature.
ditto -c -k --norsrc --noextattr --keepParent "$APP" "$OUT/Convert-Anything.zip"

"$(dirname "$0")/make-dmg.sh" "$APP" "$OUT/Convert-Anything.dmg"

SIGN_UPDATE=$(find "$DERIVED/SourcePackages/artifacts" -name sign_update -type f -perm +111 | head -1)
SIGNATURE=$("$SIGN_UPDATE" --account convert-anything "$OUT/Convert-Anything.zip")

cat > "$OUT/appcast.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
    <channel>
        <title>Convert Anything</title>
        <item>
            <title>$VERSION</title>
            <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
            <sparkle:version>$BUILD</sparkle:version>
            <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>$MIN_MACOS</sparkle:minimumSystemVersion>
            <description><![CDATA[$(cat "$NOTES")]]></description>
            <enclosure url="https://github.com/$REPO/releases/download/v$VERSION/Convert-Anything.zip" $SIGNATURE type="application/octet-stream"/>
        </item>
    </channel>
</rss>
EOF
xmllint --noout "$OUT/appcast.xml"

# README badges show the version and minimum macOS from the app just built.
swift "$(dirname "$0")/make-badges.swift" "$VERSION" "$MIN_MACOS"

echo "Convert Anything $VERSION ($BUILD) → $OUT"
echo "Commit docs/badge-*.svg with the version bump so the README shows v$VERSION."
