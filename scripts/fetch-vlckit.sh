#!/usr/bin/env bash
# Fetches the official TVVLCKit binary (VideoLAN, LGPL-2.1) that OpenIPTV uses
# to play containers AVPlayer can't open (MKV, MPEG-TS, AVI, WebM, ...).
#
# The framework is ~600 MB unpacked, so it isn't committed. Run this once after
# cloning and again whenever the pin below changes; CI runs it before building.
# The download is verified against the CocoaPods podspec's SHA-256.
set -euo pipefail

VERSION="3.7.4"
URL="https://download.videolan.org/cocoapods/prod/TVVLCKit-3.0-20260930-0854.tar.xz"
SHA256="07892cae8e59e95a23f1fcf11692f802eae106312aa5ad9782faa2556b2d65d5"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/Vendor/TVVLCKit"
STAMP="$DEST/.version"

if [[ -d "$DEST/TVVLCKit.xcframework" && -f "$STAMP" && "$(cat "$STAMP")" == "$VERSION $SHA256" ]]; then
  echo "TVVLCKit $VERSION is already in Vendor/TVVLCKit"
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "Downloading TVVLCKit $VERSION (~130 MB)..."
curl --fail --silent --show-error --location --retry 3 --output "$WORK/tvvlckit.tar.xz" "$URL"
echo "$SHA256  $WORK/tvvlckit.tar.xz" | shasum -a 256 --check --quiet

tar -xJf "$WORK/tvvlckit.tar.xz" -C "$WORK"
rm -rf "$DEST"
mkdir -p "$DEST"
mv "$WORK/TVVLCKit-binary/TVVLCKit.xcframework" "$DEST/"
cp "$WORK/TVVLCKit-binary/COPYING.txt" "$DEST/"
echo "$VERSION $SHA256" > "$STAMP"
echo "TVVLCKit $VERSION installed in Vendor/TVVLCKit"
