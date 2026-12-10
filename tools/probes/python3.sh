#!/usr/bin/env bash
. "$(dirname "$0")/_lib.sh"
has python3 || { is_mac && manca "python3" "xcode-select --install oppure brew install python"; manca "python3" "installa python3 (es. sudo apt install python3): https://www.python.org/downloads/"; }
ok "$(python3 --version 2>&1)"
