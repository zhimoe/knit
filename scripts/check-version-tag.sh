#!/usr/bin/env bash
# Verify that a release tag matches the version SSOT before publishing.
#
#   ./scripts/check-version-tag.sh v0.7.0
#
# Called by .github/workflows/release.yml; also safe to run locally.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

TAG="${1:?usage: scripts/check-version-tag.sh vX.Y.Z}"
EXPECTED="${TAG#v}"

if ! [[ "$EXPECTED" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Invalid release tag: $TAG (expected vX.Y.Z)" >&2
  exit 1
fi

NIM_VER="$(sed -n 's/.*KnitVersion\* = "\([^"]*\)".*/\1/p' src/knit/env.nim)"
JSON_VER="$(python3 -c 'import json; print(json.load(open("nimi.json"))["version"])')"
NIMBLE_VER="$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' knit.nimble)"
ISS_VER="$(sed -n 's/^#define MyAppVersion "\([^"]*\)".*/\1/p' installer/knit.iss)"
RC_VER="$(sed -n 's/.*VALUE "ProductVersion",.*"\([^"]*\)".*/\1/p' resources/knit.rc)"

if [[ -z "$NIM_VER" || "$NIM_VER" != "$JSON_VER" || "$NIM_VER" != "$NIMBLE_VER" || "$NIM_VER" != "$ISS_VER" || "$NIM_VER" != "$RC_VER" ]]; then
  echo "Version mismatch: env.nim=$NIM_VER nimi.json=$JSON_VER knit.nimble=$NIMBLE_VER knit.iss=$ISS_VER knit.rc=$RC_VER" >&2
  exit 1
fi

if [[ "$EXPECTED" != "$NIM_VER" ]]; then
  echo "Tag $TAG does not match KnitVersion $NIM_VER" >&2
  echo "Bump all five version files and re-tag before releasing." >&2
  exit 1
fi

echo "Release version OK: $TAG (KnitVersion $NIM_VER)"
