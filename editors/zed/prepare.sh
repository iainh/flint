#!/bin/sh
set -eu
cd "$(dirname "$0")"

# Zed checks out the grammar but expects parser.c to exist already.
repo=$(sed -n '/^\[grammars.flint\]/,$s/^repository = "\(.*\)"/\1/p' extension.toml)
rev=$(sed -n 's/^rev = "\(.*\)"/\1/p' extension.toml)
if [ ! -d grammars/flint/.git ]; then
  git init -q grammars/flint
  git -C grammars/flint remote add origin "$repo"
fi
git -C grammars/flint fetch --depth 1 origin "$rev"
git -C grammars/flint checkout --detach "$rev"
(
  cd grammars/flint/tree-sitter-flint
  tree-sitter generate src/grammar.json
)
cp grammars/flint/tree-sitter-flint/queries/highlights.scm languages/flint/
