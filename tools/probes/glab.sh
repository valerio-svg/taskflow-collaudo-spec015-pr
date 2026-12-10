#!/usr/bin/env bash
. "$(dirname "$0")/_lib.sh"
has glab || manca "glab" "installa GitLab CLI: https://gitlab.com/gitlab-org/cli e poi glab auth login"
ok "$(glab --version 2>&1 | head -1)"
