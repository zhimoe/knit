#!/usr/bin/env bash
# Follow the newest Nimi release tag below 1.0 by updating the exact commit
# pin in knit.nimble and the checksum/revision entry in nimble.lock.
#
# Safe to run from CI: it never downgrades when the current pin is already
# ahead of the newest tag (for example when tracking an unreleased 0.x branch).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

NIMI_URL="${NIMI_URL:-https://github.com/zhimoe/nimi.git}"
NIMI_HTTPS="https://github.com/zhimoe/nimi"
NIMBLE_FILE="knit.nimble"
LOCK_FILE="nimble.lock"

write_outputs() {
  [[ -n "${GITHUB_OUTPUT:-}" ]] || return 0
  {
    echo "changed=$1"
    echo "old_sha=$2"
    echo "new_sha=$3"
    echo "new_tag=$4"
  } >> "$GITHUB_OUTPUT"
}

current="$(sed -n "s|.*${NIMI_HTTPS}#\([0-9a-f]\{40\}\).*|\1|p" "$NIMBLE_FILE" | head -n 1)"
if [[ -z "$current" ]]; then
  echo "ERROR: cannot find pinned Nimi commit in $NIMBLE_FILE" >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Metadata only: we just need commits/tags to resolve versions and ancestry.
git clone -q --filter=blob:none --no-checkout --no-single-branch "$NIMI_URL" "$work/nimi"
git -C "$work/nimi" tag --list > "$work/tags.txt"

latest_tag="$(python3 - "$work/tags.txt" <<'PY'
import re
import sys

tags = []
for raw in open(sys.argv[1]):
    tag = raw.strip()
    match = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", tag)
    if not match:
        continue
    version = tuple(int(part) for part in match.groups())
    # Only follow releases below 1.0.0.
    if version[0] == 0:
        tags.append((version, tag))
if tags:
    print(max(tags)[1])
PY
)"

if [[ -z "$latest_tag" ]]; then
  echo "No Nimi release tag < 1.0 found; keeping $current."
  write_outputs false "$current" "$current" ""
  exit 0
fi

latest="$(git -C "$work/nimi" rev-list -n 1 "$latest_tag")"
echo "Nimi pinned: $current; latest tag < 1.0: $latest_tag ($latest)"

if [[ "$latest" == "$current" ]]; then
  echo "Already up to date."
  write_outputs false "$current" "$current" "$latest_tag"
  exit 0
fi

if git -C "$work/nimi" cat-file -e "${current}^{commit}" 2>/dev/null; then
  if git -C "$work/nimi" merge-base --is-ancestor "$latest" "$current"; then
    echo "Current pin $current is ahead of $latest_tag; keeping it (no downgrade)."
    write_outputs false "$current" "$current" "$latest_tag"
    exit 0
  fi
fi

python3 - "$NIMBLE_FILE" "$current" "$latest" "$NIMI_HTTPS" <<'PY'
from pathlib import Path
import sys

path, old, new, url = sys.argv[1:5]
p = Path(path)
text = p.read_text()
needle = f"{url}#{old}"
if needle not in text:
    raise SystemExit(f"pinned Nimi URL not found in {path}")
p.write_text(text.replace(needle, f"{url}#{new}", 1))
PY

# Refresh the lockfile (fetches the new commit and recomputes its checksum).
# Nimble adds the compiler itself to the lock when requirements change; keep
# the existing lock shape (Nimi only) so CI's Nim version stays independent.
had_nim="$(python3 - "$LOCK_FILE" <<'PY'
import json
import sys

try:
    data = json.load(open(sys.argv[1]))
    print("yes" if "nim" in data.get("packages", {}) else "no")
except FileNotFoundError:
    print("no")
PY
)"

nimble lock --refresh >/dev/null

python3 - "$LOCK_FILE" "$had_nim" "$latest" <<'PY'
import json
import sys

path, had_nim, expected = sys.argv[1:4]
with open(path) as handle:
    data = json.load(handle)
packages = data.get("packages", {})
if had_nim == "no":
    packages.pop("nim", None)
nimi = packages.get("nimi", {})
if nimi.get("vcsRevision") != expected:
    raise SystemExit(f"nimble.lock was not updated to {expected}: {nimi.get('vcsRevision')}")
with open(path, "w") as handle:
    handle.write(json.dumps(data, indent=2) + "\n")
PY

echo "Updated Nimi pin to $latest_tag ($latest)."
write_outputs true "$current" "$latest" "$latest_tag"
