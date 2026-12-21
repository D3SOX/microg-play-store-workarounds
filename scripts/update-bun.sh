#!/usr/bin/env bash
# Pins the latest Bun release in .bun-version, which the checks run with. Prints
# the new version, or nothing when the pinned release is already the latest.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
FILE="$ROOT/.bun-version"

fail() {
  echo "$*" >&2
  exit 1
}

OLD_VERSION=$(cat "$FILE")
[[ "$OLD_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "Could not read the pinned Bun version"

# Without a tag, gh shows the latest release, which is never a canary build.
TAG=$(gh release view -R oven-sh/bun --json tagName -q .tagName)
VERSION=${TAG#bun-v}
[[ "$TAG" == bun-v* && "$VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "Unexpected Bun tag: $TAG"
NEWEST=$(printf '%s\n' "$OLD_VERSION" "$VERSION" | sort -V | tail -n 1)
[[ "$VERSION" != "$OLD_VERSION" && "$NEWEST" == "$VERSION" ]] || exit 0

echo "$VERSION" > "$FILE"
echo "$VERSION"
