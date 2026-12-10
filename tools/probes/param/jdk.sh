#!/usr/bin/env bash
# jdk<N> — un JDK con versione principale N (o superiore) e javac.
. "$(dirname "$0")/../_lib.sh"
n="${1:-}"; case "$n" in ''|*[!0-9]*) manca "versione non indicata" "usa jdk<N>, es. jdk17" ;; esac
hint="installa un JDK $n (es. brew install --cask temurin@$n, sdk install java $n-tem, apt install openjdk-$n-jdk) e imposta JAVA_HOME"
if is_mac && [ -x /usr/libexec/java_home ] && h="$(/usr/libexec/java_home -v "$n+" 2>/dev/null)"; then java="$h/bin/java"
elif [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/java" ]; then java="$JAVA_HOME/bin/java"
elif has java; then java="$(command -v java)"
else manca "JDK $n" "$hint"; fi
v="$("$java" -version 2>&1 | sed -n 's/.*version "\([^"]*\)".*/\1/p' | head -1)"
case "$v" in 1.*) major="$(printf '%s' "$v" | cut -d. -f2)" ;; *) major="${v%%[.+-]*}" ;; esac
case "$major" in ''|*[!0-9]*) manca "versione di java illeggibile ($v)" "$hint" ;; esac
[ "$major" -ge "$n" ] || manca "JDK $n (trovato $v in $java)" "$hint"
[ -x "$(dirname "$java")/javac" ] || has javac || manca "javac (c'è solo un JRE $v)" "$hint"
ok "JDK $v ($java)"
