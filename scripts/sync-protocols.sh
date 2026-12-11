#!/usr/bin/env bash
set -euo pipefail

REF="${1:-main}"
ARCHIVE_URL="https://codeberg.org/river/river/archive/${REF}.tar.gz"

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

echo "Fetching river protocol/ (${REF})..."
curl -fsSL "$ARCHIVE_URL" | tar -xz -C "$tmp_dir" --wildcards 'river/protocol/*.xml'

mkdir -p protocol
rm -f protocol/*.xml
cp "$tmp_dir"/river/protocol/*.xml protocol/

echo "Done. Protocol diff:"
git status -s protocol/
git diff --stat protocol/ || true
