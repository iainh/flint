#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
tree-sitter generate --no-parser --output "$out" grammar.js
if ! cmp src/grammar.json "$out/grammar.json"; then
    echo 'Run tree-sitter generate in tree-sitter-flint and commit src/grammar.json with grammar.js.' >&2
    exit 1
fi
