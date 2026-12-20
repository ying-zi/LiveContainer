#!/bin/sh
# Package the archive produced by the workflow into an unsigned IPA.
# Usage: sh .github/build_github.sh <archive.xcarchive>
set -eux

ARCHIVE="${1:-archive.xcarchive}"
WORKSPACE="${GITHUB_WORKSPACE:-$PWD}"
BUILD_DIR="$(mktemp -d /tmp/livecontainer-build.XXXXXX)"

cd "$BUILD_DIR"
rm -rf Payload
cp -R "$WORKSPACE/$ARCHIVE/Products/Applications" Payload
rm -rf Payload/LiveContainer.app/Frameworks/SideStoreSupport.framework
# Short-name symlink for rewritten jailbreak hook-engine dependencies:
# @rpath/libsubstrate.dylib -> bundled CydiaSubstrate (same file, no dual instance)
ln -sf CydiaSubstrate.framework/CydiaSubstrate Payload/LiveContainer.app/Frameworks/libsubstrate.dylib
find Payload -type d -name "_CodeSignature" -prune -exec rm -rf {} +
find Payload -name "embedded.mobileprovision" -delete

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Payload/LiveContainer.app/Info.plist)
echo "LiveContainer version: $version"
if [ "$version" != "3.8.16" ]; then
  echo "Unexpected version: $version (custom branch is pinned to upstream 3.8.16; update this check when rebasing)" >&2
  exit 1
fi

zip -qry "$WORKSPACE/LiveContainer.ipa" Payload -x "._*" -x ".DS_Store" -x "__MACOSX"
ls -lh "$WORKSPACE/LiveContainer.ipa"
