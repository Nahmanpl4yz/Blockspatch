#!/bin/bash
# Needs macOS + Xcode command line tools. Produces build/Blockspatch.ipa (unsigned; TrollStore signs on install).
set -euo pipefail
cd "$(dirname "$0")"
rm -rf build && mkdir -p build/Payload/Blockspatch.app
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
xcrun swiftc -sdk "$SDK" -target arm64-apple-ios13.0 -parse-as-library -O \
  Sources/*.swift -o build/Payload/Blockspatch.app/Blockspatch
cp Info.plist build/Payload/Blockspatch.app/Info.plist
if [ -d Resources ]; then cp -R Resources/. build/Payload/Blockspatch.app/; fi
printf 'APPL????' > build/Payload/Blockspatch.app/PkgInfo
# optional fake-sign (TrollStore also does this itself)
if command -v ldid >/dev/null; then ldid -S build/Payload/Blockspatch.app/Blockspatch || true; fi
(cd build && zip -qry Blockspatch.ipa Payload)
echo "Built build/Blockspatch.ipa"
