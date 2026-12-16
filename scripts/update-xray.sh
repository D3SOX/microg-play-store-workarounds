#!/usr/bin/env bash
# Pins the latest Xray-core release in playstore-xray-privacy-filter. Prints the
# new version, or nothing when the pinned release is already the latest.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODDIR="$ROOT/modules/playstore-xray-privacy-filter"
PROP="$MODDIR/module.prop"
REPO="XTLS/Xray-core"
ASSET="Xray-android-arm64-v8a.zip"

fail() {
  echo "$*" >&2
  exit 1
}

OLD_VERSION=$(sed -n 's/^XRAY_VERSION="\(v[0-9.]*\)"$/\1/p' "$MODDIR/customize.sh")
OLD_SHA=$(sed -n 's/^XRAY_ZIP_SHA256="\([0-9a-f]\{64\}\)"$/\1/p' "$MODDIR/customize.sh")
[[ -n "$OLD_VERSION" && -n "$OLD_SHA" ]] || fail "Could not read the pinned Xray-core release"

VERSION=$(gh release view -R "$REPO" --json tagName -q .tagName)
[[ "$VERSION" =~ ^v[0-9]+(\.[0-9]+)*$ ]] || fail "Unexpected Xray-core tag: $VERSION"
NEWEST=$(printf '%s\n' "$OLD_VERSION" "$VERSION" | sort -V | tail -n 1)
[[ "$VERSION" != "$OLD_VERSION" && "$NEWEST" == "$VERSION" ]] || exit 0

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
gh release download "$VERSION" -R "$REPO" -p "$ASSET" -D "$WORK"
SHA=$(sha256sum "$WORK/$ASSET" | cut -d ' ' -f 1)
DIGEST=$(gh release view "$VERSION" -R "$REPO" --json assets \
  -q ".assets[] | select(.name == \"$ASSET\") | .digest")
[[ "$DIGEST" == "sha256:$SHA" ]] || fail "$ASSET does not match the digest GitHub lists for it"
# customize.sh installs the xray executable from the archive's top level.
grep -qx xray < <(unzip -Z1 "$WORK/$ASSET") || fail "$ASSET has no xray executable"

sed -i "s/${OLD_VERSION//./\\.}/$VERSION/g; s/$OLD_SHA/$SHA/g" \
  "$MODDIR/customize.sh" "$MODDIR/README.md" "$MODDIR/XRAY-NOTICE.txt"

# Root managers only offer a higher versionCode, so bump the version unless it
# already went up since the last release.
code() { sed -n 's/^versionCode=\([0-9]*\)$/\1/p'; }
TAG=$(git -C "$ROOT" describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)
RELEASED=""
[[ -z "$TAG" ]] || RELEASED=$(git -C "$ROOT" show "$TAG:${PROP#"$ROOT"/}" 2>/dev/null | code)
if [[ -n "$RELEASED" ]] && (($(code < "$PROP") <= RELEASED)); then
  awk -F= -v OFS== '
    $1 == "version" { n = split($2, v, "."); v[n]++; $2 = v[1]; for (i = 2; i <= n; i++) $2 = $2 "." v[i] }
    $1 == "versionCode" { $2++ }
    { print }' "$PROP" > "$WORK/module.prop"
  cat "$WORK/module.prop" > "$PROP"
fi

echo "$VERSION"
