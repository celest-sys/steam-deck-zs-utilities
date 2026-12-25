#!/usr/bin/env bash
# Build the plugin into an installable Decky zip: out/zs-utilities-v<version>.zip.
# Needs Node.js (for npx) and zip. pnpm 9 runs through npx, no global install.
set -euo pipefail
cd "$(dirname "$0")/.."

pnpm() { npx --yes pnpm@9 "$@"; }
pnpm install --frozen-lockfile
pnpm run build

name=zs-utilities
version=$(node -p 'require("./package.json").version')
zip_path="$PWD/out/$name-v$version.zip"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

mkdir -p "$stage/$name" out
cp -r dist py_modules main.py plugin.json package.json LICENSE README.md "$stage/$name/"
rm -f "$zip_path" # zip would otherwise add to the old archive
(cd "$stage" && zip -qr "$zip_path" "$name" -x '*__pycache__*')
echo "Built out/$name-v$version.zip"
