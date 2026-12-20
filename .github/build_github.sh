#!/bin/sh
# Bootstrap build for the custom/3.8.16 branch.
#
# The branch tree is still being synced file-by-file through the GitHub API,
# so this script builds from a pristine upstream 3.8.16 checkout plus the
# custom patch stored at the repository root, then packages an unsigned IPA.
# Once the branch tree is fully synced this can go back to packaging the
# archive produced by the workflow's Archive step.
set -eux

UPSTREAM_SHA="8db91242de6e8aba139bbb97dcd897dc7ea6294b"
WORKSPACE="${GITHUB_WORKSPACE:-$PWD}"
BUILD_DIR="$(mktemp -d /tmp/livecontainer-build.XXXXXX)"
SRC_DIR="$BUILD_DIR/src"

echo "Cloning upstream LiveContainer at $UPSTREAM_SHA"
git clone --quiet https://github.com/LiveContainer/LiveContainer.git "$SRC_DIR"
cd "$SRC_DIR"
git checkout --quiet "$UPSTREAM_SHA"
git submodule update --init --recursive

echo "Applying custom 3.8.16 patch"
python3 -c "import base64,gzip,sys; sys.stdout.buffer.write(gzip.decompress(base64.b64decode(open(sys.argv[1],'rb').read())))" "$WORKSPACE/custom-3.8.16.patch.gz.b64" > "$BUILD_DIR/custom.patch"
git apply "$BUILD_DIR/custom.patch"

# Prefer the newest Xcode installed on the runner (upstream needs Xcode 27).
LATEST_XCODE="$(ls -d /Applications/Xcode*.app 2>/dev/null | sort -V | tail -1 || true)"
if [ -n "$LATEST_XCODE" ]; then
  echo "Selecting $LATEST_XCODE"
  sudo xcode-select -s "$LATEST_XCODE/Contents/Developer" || true
fi
xcodebuild -version

echo "Archiving"
xcodebuild archive \
  -archivePath "$BUILD_DIR/archive" \
  -scheme LiveContainer \
  -project LiveContainer.xcodeproj \
  -sdk iphoneos \
  -arch arm64 \
  -configuration Release

echo "Packaging unsigned IPA"
cd "$BUILD_DIR"
rm -rf Payload
mv "$BUILD_DIR/archive.xcarchive/Products/Applications" Payload
rm -rf Payload/LiveContainer.app/Frameworks/SideStoreSupport.framework
# Short-name symlink for rewritten jailbreak hook-engine dependencies:
# @rpath/libsubstrate.dylib -> bundled CydiaSubstrate (same file, no dual instance)
ln -sf CydiaSubstrate.framework/CydiaSubstrate Payload/LiveContainer.app/Frameworks/libsubstrate.dylib
find Payload -type d -name "_CodeSignature" -prune -exec rm -rf {} +
find Payload -name "embedded.mobileprovision" -delete

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Payload/LiveContainer.app/Info.plist)
echo "LiveContainer version: $version"
if [ "$version" != "3.8.16" ]; then
  echo "Unexpected version: $version" >&2
  exit 1
fi

zip -qry "$WORKSPACE/LiveContainer.ipa" Payload -x "._*" -x ".DS_Store" -x "__MACOSX"
cp "$WORKSPACE/LiveContainer.ipa" "$WORKSPACE/LiveContainer-3.8.16-unsigned.ipa"
ls -lh "$WORKSPACE"/*.ipa
