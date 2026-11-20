#!/bin/sh
# Builds apple-mail-mcp and packages it as a .mcpb bundle and a zip in dist/ (decision 0009).
#
#   scripts/release.sh --unsigned          local, unsigned package (development only)
#   scripts/release.sh                     signed and notarized; needs, in the environment:
#       SIGNING_IDENTITY  "Developer ID Application: <name> (<TEAMID>)"
#       NOTARY_PROFILE    a notarytool keychain profile (xcrun notarytool store-credentials)
#
# Signing identities stay in the owner's keychain; this script never reads or prints them beyond passing the names.
set -eu

unsigned=0
[ "${1:-}" = "--unsigned" ] && unsigned=1
if [ "$unsigned" -eq 0 ] && { [ -z "${SIGNING_IDENTITY:-}" ] || [ -z "${NOTARY_PROFILE:-}" ]; }; then
  echo "release.sh: set SIGNING_IDENTITY and NOTARY_PROFILE, or pass --unsigned for a local package" >&2
  exit 2
fi

root=$(cd "$(dirname "$0")/.." && pwd)
version=$(tr -d '[:space:]' < "$root/VERSION")
dist="$root/dist"
stage="$dist/apple-mail-mcp-$version"
binary="$root/Packages/Core/.build/release/apple-mail-mcp"
mcpb="@anthropic-ai/mcpb@2.1.2"   # pinned in .agents/project/formal-resources.json

swift build --package-path "$root/Packages/Core" -c release --product apple-mail-mcp
grep -q "let serverVersion = \"$version\"" "$root/Packages/Core/Sources/AppleMailMCP/main.swift" || {
  echo "release.sh: serverVersion in main.swift does not match VERSION ($version)" >&2
  exit 1
}

rm -rf "$stage"
mkdir -p "$stage/server"
cp "$binary" "$stage/server/apple-mail-mcp"
sed "s/\${VERSION}/$version/" "$root/packaging/mcpb/manifest.json" > "$stage/manifest.json"
cp "$root/LICENSE" "$root/NOTICE" "$stage/"

if [ "$unsigned" -eq 0 ]; then
  codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$stage/server/apple-mail-mcp"
  ditto -c -k "$stage/server/apple-mail-mcp" "$dist/notarize.zip"
  xcrun notarytool submit "$dist/notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  rm -f "$dist/notarize.zip"
fi

npx -y "$mcpb" validate "$stage/manifest.json"
npx -y "$mcpb" pack "$stage" "$dist/apple-mail-mcp-$version.mcpb"
(cd "$dist" && ditto -c -k --keepParent "apple-mail-mcp-$version" "apple-mail-mcp-$version.zip")
(cd "$dist" && shasum -a 256 "apple-mail-mcp-$version.mcpb" "apple-mail-mcp-$version.zip" > "SHA256SUMS-$version")
echo "release.sh: wrote $dist/apple-mail-mcp-$version.mcpb and .zip ($( [ "$unsigned" -eq 1 ] && echo unsigned || echo signed and notarized ))"
