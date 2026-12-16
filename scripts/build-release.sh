#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DIST="$ROOT/dist"
rm -rf "$DIST"
mkdir -p "$DIST"

# Never package local build output: base module builds contain Google's APK.
EXCLUDE=('*.zip' '*.apk' 'bin/xray')

# Source-only base bundle. The user's Play Store APK is intentionally absent.
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/playstore_base_module_source"
cp -a "$ROOT/modules/playstore-base/." "$TMP/playstore_base_module_source/"
(
  cd "$TMP"
  zip -qr "$DIST/playstore_base_module_source.zip" playstore_base_module_source \
    -x "${EXCLUDE[@]/#/playstore_base_module_source/}"
)

# With RELEASE_TAG and GITHUB_REPOSITORY set, also write to dist/update the
# update JSON that each module's updateJson points at, for root managers to
# offer updates, and the changelog that the JSON links. The release workflow
# publishes them on the update branch. Build from a checkout of the tag.
RELEASE_URL=""
if [[ -n "${RELEASE_TAG:-}" ]]; then
  [[ "$RELEASE_TAG" =~ ^v[0-9.]+$ && "${GITHUB_REPOSITORY:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
    echo "Invalid RELEASE_TAG or GITHUB_REPOSITORY" >&2
    exit 1
  }
  RELEASE_URL="https://github.com/$GITHUB_REPOSITORY/releases/download/$RELEASE_TAG"
  mkdir "$DIST/update"
  PREVIOUS=$(git -C "$ROOT" describe --tags --abbrev=0 --match 'v*' HEAD^ 2>/dev/null || true)
fi

# Writes the changelog that root managers show for an update of a module: the
# commits since the previous release that changed the files in its ZIP.
changelog() {
  local name dir=$1 commits
  name=$(sed -n 's/^name=//p' "$ROOT/$dir/module.prop")
  commits=$(git -C "$ROOT" log --no-merges --format='- %s' "${PREVIOUS:+$PREVIOUS..}HEAD" \
    -- "$dir" ":(exclude)$dir/*.md")
  printf '## %s %s\n\n%s\n\n[All changes in %s](https://github.com/%s/releases/tag/%s)\n' \
    "$name" "$VERSION" "${commits:-"- No changes since $PREVIOUS."}" \
    "$RELEASE_TAG" "$GITHUB_REPOSITORY" "$RELEASE_TAG"
}

# Module metadata is the source of truth for archive names. The playstore-base
# ZIP has no APKs. Its installer copies the installed Play Store and GmsCore.
for MODULE in playstore-xray-privacy-filter play-provenance-repair omk-keybox-updater playstore-base/module-src; do
  MODDIR="$ROOT/modules/$MODULE"
  ID=$(sed -n 's/^id=//p' "$MODDIR/module.prop")
  VERSION=$(sed -n 's/^version=//p' "$MODDIR/module.prop")
  VERSION_CODE=$(sed -n 's/^versionCode=//p' "$MODDIR/module.prop")
  UPDATE_JSON=$(sed -n 's/^updateJson=//p' "$MODDIR/module.prop")
  [[ "$ID" =~ ^[a-zA-Z0-9_]+$ && "$VERSION" =~ ^[0-9]+(\.[0-9]+)*$ && "$VERSION_CODE" =~ ^[1-9][0-9]*$ &&
    "$UPDATE_JSON" == https://raw.githubusercontent.com/*/*/update/"$ID".json ]] || {
    echo "Invalid module metadata: $MODULE" >&2
    exit 1
  }
  SUFFIX=""
  [[ "$MODULE" != playstore-xray-privacy-filter ]] || SUFFIX="-arm64"
  ARCHIVE="${ID}-v${VERSION}${SUFFIX}.zip"
  (
    cd "$MODDIR"
    zip -qr "$DIST/$ARCHIVE" . -x "${EXCLUDE[@]}"
  )
  if [[ -n "$RELEASE_URL" ]]; then
    changelog "modules/$MODULE" > "$DIST/update/$ID-changelog.md"
    printf '{\n  "version": "%s",\n  "versionCode": %s,\n  "zipUrl": "%s",\n  "changelog": "%s"\n}\n' \
      "$VERSION" "$VERSION_CODE" "$RELEASE_URL/$ARCHIVE" "${UPDATE_JSON%.json}-changelog.md" > "$DIST/update/$ID.json"
  fi
done

# Print hashes for the build log without creating separate checksum assets.
sha256sum "$DIST"/*.zip
