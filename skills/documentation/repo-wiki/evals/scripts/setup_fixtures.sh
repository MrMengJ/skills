#!/usr/bin/env bash
# Extract the repo-wiki eval fixtures into evals/.fixtures.
# Idempotent: reuses a complete extraction and prints FIXTURES_DIR.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SKILL_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
ARCHIVE="$SKILL_DIR/evals/files/fixtures.tar.gz"
DEST="$SKILL_DIR/evals/.fixtures"

required=(kb-app-with_skill kb-app-without_skill dsh-with_skill dsh-without_skill)

complete=true
for d in "${required[@]}"; do
    if [ ! -d "$DEST/$d/.git" ] || [ ! -d "$DEST/$d/.wiki" ]; then
        complete=false
        break
    fi
done

if [ "$complete" = true ]; then
    echo "FIXTURES_DIR: $DEST"
    exit 0
fi

if [ ! -f "$ARCHIVE" ]; then
    echo "ERROR: fixture archive not found: $ARCHIVE" >&2
    exit 1
fi

TMP="$DEST.tmp.$$"
rm -rf "$TMP"
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT

tar -xzf "$ARCHIVE" -C "$TMP"

for d in "${required[@]}"; do
    if [ ! -d "$TMP/$d" ]; then
        echo "ERROR: archive is missing $d" >&2
        exit 1
    fi
done

# Another run may have completed the same extraction while this one worked.
if [ -e "$DEST" ]; then
    if [ -d "$DEST/kb-app-with_skill/.git" ] && [ -d "$DEST/dsh-without_skill/.git" ]; then
        rm -rf "$TMP"
        echo "FIXTURES_DIR: $DEST"
        exit 0
    fi
    rm -rf "$DEST"
fi

mv "$TMP" "$DEST"
echo "FIXTURES_DIR: $DEST"
