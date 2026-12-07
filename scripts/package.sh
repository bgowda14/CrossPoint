#!/bin/bash
# Builds what a release publishes, into dist/. Uploads nothing.
#   scripts/package.sh [BASE_URL]
#   dist/crosspoint/                 the plugin folder (claude --plugin-dir dist/crosspoint)
#   dist/crosspoint-plugin-V.zip     the plugin as one small download
#   dist/marketplace.json        for BASE_URL: installs that zip, checked against its SHA-256 (no repository clone)
# At a release, upload the zip, then copy dist/marketplace.json to .claude-plugin/marketplace.json and push: that file is what users add.
#   dist/local-marketplace/      the same plugin as a folder marketplace, for testing an install on this Mac
set -euo pipefail
cd "$(dirname "$0")/.."
V=$(python3 -c 'import json; print(json.load(open("plugin/.claude-plugin/plugin.json"))["version"])')
grep -q "current = \"$V\"" Sources/CrossPointKit/Support.swift || { echo "plugin.json and CrossPointVersion differ"; exit 1; }
BASE="${1:-https://github.com/bgowda14/CrossPoint/releases/download/v$V}"
rm -rf dist; mkdir -p dist/crosspoint/libexec
for A in arm64 x86_64; do
  swift build -c release --triple "$A-apple-macosx14.0" --scratch-path ".build/$A" -Xswiftc -gnone -Xswiftc -file-prefix-map -Xswiftc "$PWD=." 2>&1 | tail -1
done
lipo -create -output dist/crosspoint/libexec/crosspoint .build/arm64/release/crosspoint .build/x86_64/release/crosspoint
strip -x dist/crosspoint/libexec/crosspoint 2>/dev/null
codesign --force --sign "${SIGN_IDENTITY:--}" --identifier io.github.bgowda14.crosspoint --options runtime dist/crosspoint/libexec/crosspoint
cp -R plugin/ dist/crosspoint/
cp LICENSE NOTICE README.md dist/crosspoint/
cp assets/icon.png dist/crosspoint/.claude-plugin/icon.png 2>/dev/null || true
if strings -a dist/crosspoint/libexec/crosspoint | grep -q "$HOME"; then echo "the program contains this Mac's home path"; exit 1; fi
claude plugin validate --strict dist/crosspoint
find dist/crosspoint -exec touch -t 202601010000 {} +
(cd dist && find crosspoint -type f | LC_ALL=C sort | zip -X -q "crosspoint-plugin-$V.zip" -@)
SUM=$(shasum -a 256 "dist/crosspoint-plugin-$V.zip" | cut -d' ' -f1)
python3 - "$V" "$BASE" "$SUM" <<'PY'
import json, os, shutil, sys
v, base, digest = sys.argv[1:]
def market(source): return {"name": "crosspoint", "description": "CrossPoint: switch agents, keep your context", "owner": {"name": "Bharath Gowda"},
    "plugins": [{"name": "crosspoint", "description": "Move a conversation between Claude Code and Codex, by hand or at a usage limit, and come back with everything that happened", "source": source}]}
json.dump(market({"source": "archive", "url": f"{base}/crosspoint-plugin-{v}.zip", "sha256": digest}), open("dist/marketplace.json", "w"), indent=2)
os.makedirs("dist/local-marketplace/.claude-plugin"); shutil.copytree("dist/crosspoint", "dist/local-marketplace/crosspoint")
json.dump(market("./crosspoint"), open("dist/local-marketplace/.claude-plugin/marketplace.json", "w"), indent=2)
PY
echo "crosspoint-plugin-$V.zip  $(du -h "dist/crosspoint-plugin-$V.zip" | cut -f1 | tr -d ' ')  sha256 $SUM"
lipo -archs dist/crosspoint/libexec/crosspoint
