#!/usr/bin/env bash
# Builds the web dashboard and prints the path of its folder. Needs Node.js.
set -euo pipefail
cd "$(dirname "$0")/../web"
if ! command -v npm >/dev/null; then
  # Only prereleases have a hyphen in their version.
  newest="$( (cd "$HOME/.nvm/versions/node" && ls) 2>/dev/null | grep -v '[-]' | sort -V | tail -1 || true)"
  for folder in /opt/homebrew/bin /usr/local/bin "$HOME/.nvm/versions/node/$newest/bin"; do
    if [ -x "$folder/npm" ]; then PATH="$folder:$PATH"; break; fi
  done
fi
command -v npm >/dev/null || { echo "build_page: install Node.js first (brew install node)" >&2; exit 1; }
npm ci --ignore-scripts --no-audit --no-fund >&2
npm run build >&2
echo "$PWD/dist"
