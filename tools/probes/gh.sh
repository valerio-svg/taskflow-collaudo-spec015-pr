#!/usr/bin/env bash
. "$(dirname "$0")/_lib.sh"
has gh || manca "gh" "installa GitHub CLI: https://cli.github.com/ e poi gh auth login"
ok "$(gh --version 2>&1 | head -1)"
