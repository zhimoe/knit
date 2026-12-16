#!/bin/sh
# Exercise the real window with isolated settings, warm cache and a failed scan.
set -eu
bin="${1:?provide path to knit}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export KNIT_DATA_DIR="$tmp/data" KNIT_SMOKE_OUT="$tmp/paint"
unset NIMI_SMOKE_OUT NIMI_SMOKE
root="$(cd "$(dirname "$0")/.." && pwd)"
NIMI_GENERATE="$tmp/generated.ts" "$bin"
cmp "$root/web/src/nimi-generated.ts" "$tmp/generated.ts"
mkdir -p "$KNIT_DATA_DIR/blobs"
touch -t 202001010000 "$KNIT_DATA_DIR/blobs/b12345678.json"
check_paint() {
  rm -f "$KNIT_SMOKE_OUT"
  "$bin" --smoke
  grep "^first_paint repos=$1 " "$KNIT_SMOKE_OUT"
}
check_paint 0
test ! -e "$KNIT_DATA_DIR/blobs/b12345678.json"
git init -q "$tmp/work/one"
python3 - "$tmp/work" > "$KNIT_DATA_DIR/settings.json" <<'PY'
import json, sys
print(json.dumps(dict(root=sys.argv[1], schemaVersion=2)))
PY
check_paint 1
git init -q "$tmp/work/two"
check_paint 2
# A directory at the index file's location makes the atomic cache write fail.
mv "$KNIT_DATA_DIR/index.json" "$tmp/saved-index"
mkdir "$KNIT_DATA_DIR/index.json"
rm -f "$KNIT_SMOKE_OUT"
if "$bin" --smoke; then
  echo "Smoke incorrectly succeeded after scan failure" >&2
  exit 1
fi
test ! -e "$KNIT_SMOKE_OUT"
grep -q "frontend startup failed" "$KNIT_DATA_DIR/logs/knit.log"
