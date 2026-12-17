#!/usr/bin/env bash
# Fast static & type check gate for Knit (host + frontend + version SSOT).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "=== version SSOT check ==="
NIM_VER="$(sed -n 's/.*KnitVersion\* = "\([^"]*\)".*/\1/p' src/knit/env.nim)"
JSON_VER="$(python3 -c 'import json; print(json.load(open("nimi.json"))["version"])')"
NIMBLE_VER="$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' knit.nimble)"
ISS_VER="$(sed -n 's/^#define MyAppVersion "\([^"]*\)".*/\1/p' installer/knit.iss)"
RC_VER="$(sed -n 's/.*VALUE "ProductVersion",.*"\([^"]*\)".*/\1/p' resources/knit.rc)"
if [[ -z "$NIM_VER" || "$NIM_VER" != "$JSON_VER" || "$NIM_VER" != "$NIMBLE_VER" || "$NIM_VER" != "$ISS_VER" || "$NIM_VER" != "$RC_VER" ]]; then
  echo "Version mismatch: env.nim=$NIM_VER nimi.json=$JSON_VER knit.nimble=$NIMBLE_VER knit.iss=$ISS_VER knit.rc=$RC_VER" >&2
  exit 1
fi

echo "=== Nimi dependency (Nimble) ==="
nimble install -d
nimble setup

echo "=== frontend build & TypeScript check ==="
(cd web && bun install --frozen-lockfile && bun test && bun run build && bunx -p typescript tsc --noEmit)

COMMON=(
  --hints:off
  --warningAsError:UnusedImport:on
)

echo "=== Nim static check [host libgit2 path] ==="
nim check "${COMMON[@]}" -d:knitLibgit2 src/main.nim

echo "=== Nim static check [host embedded / CLI-only] ==="
nim check "${COMMON[@]}" -d:knitNoLibgit2 -d:knitEmbedWeb src/main.nim

echo "=== Nim static check [windows-amd64 cross] ==="
nim check "${COMMON[@]}" --os:windows --cpu:amd64 -d:knitNoLibgit2 -d:knitEmbedWeb -d:knitEmbedWebView2 src/main.nim

echo "=== Nim static check [linux-amd64 cross] ==="
nim check "${COMMON[@]}" --os:linux --cpu:amd64 -d:knitNoLibgit2 -d:knitEmbedWeb src/main.nim

echo "=== Nim static check [tests libgit2 + CLI-only] ==="
nim check "${COMMON[@]}" -d:knitLibgit2 tests/test_all.nim
nim check "${COMMON[@]}" -d:knitNoLibgit2 tests/test_all.nim

echo "=== Nim static check [tests linux/windows cross] ==="
nim check "${COMMON[@]}" --os:linux --cpu:amd64 -d:knitNoLibgit2 tests/test_all.nim
nim check "${COMMON[@]}" --os:windows --cpu:amd64 -d:knitNoLibgit2 tests/test_all.nim

echo "All static & type checks passed."
