#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
base64 -D -i branding/OrbitIcon.jpg.b64 -o "$tmp/OrbitIcon.jpg"
sips -z 1024 1024 -s format png "$tmp/OrbitIcon.jpg" --out Orbit/Assets.xcassets/AppIcon.appiconset/OrbitIcon.png
