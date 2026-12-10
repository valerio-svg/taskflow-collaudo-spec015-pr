#!/usr/bin/env bash
. "$(dirname "$0")/_lib.sh"
has node || manca "node" "installa Node.js LTS: https://nodejs.org/ (o nvm install --lts)"
ok "node $(node --version 2>&1)"
