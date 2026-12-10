#!/usr/bin/env bash
. "$(dirname "$0")/_lib.sh"
has git || manca "git" "installa git: https://git-scm.com/downloads"
ok "$(git --version)"
