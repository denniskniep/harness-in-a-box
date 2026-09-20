#!/usr/bin/env bash
set -euo pipefail

/sandbox/activate-skills.sh "clean-architecture"

# OpenShell intercepts outbound TLS with its own CA (network policy enforcement)
# JVM keeps its own separate cacerts store with no equivalent env var, so mvn/java fail
# TLS validation (PKIX path building failed) without this. The CA is injected by OpenShell at
# container start, so it can't be imported at image build time.
KEYTOOL=/sandbox/corretto-21/bin/keytool

if [ -f /etc/openshell-tls/openshell-ca.pem ] && \
   ! "$KEYTOOL" -list -cacerts -storepass changeit -alias openshell-sandbox-ca >/dev/null 2>&1; then
    "$KEYTOOL" -importcert -cacerts -storepass changeit -noprompt \
        -alias openshell-sandbox-ca -file /etc/openshell-tls/openshell-ca.pem >/dev/null 2>&1
fi

# Maven's default transport (maven-resolver-transport-http) ignores http_proxy/https_proxy env
# vars and -Dhttp.proxyHost JVM properties -- it only reads <proxies> from ~/.m2/settings.xml.
# Generate one from the sandbox's own proxy env vars so mvn works out of the box behind a
# proxy. Skipped if there's no proxy configured, or the user already has a settings.xml.
proxy_entry() {
    local id="$1" url="$2"
    [ -z "$url" ] && return
    local hostport="${url#*://}"; hostport="${hostport%%/*}"
    local host="${hostport%%:*}" port="${hostport##*:}"
    [ "$port" = "$host" ] && port=80
    cat <<EOF
    <proxy>
      <id>$id</id>
      <active>true</active>
      <protocol>http</protocol>
      <host>$host</host>
      <port>$port</port>
      <nonProxyHosts>${no_proxy//,/|}</nonProxyHosts>
    </proxy>
EOF
}

if [ -n "${http_proxy:-}${https_proxy:-}" ] && [ ! -f "$HOME/.m2/settings.xml" ]; then
    mkdir -p "$HOME/.m2"
    {
        echo '<settings xmlns="http://maven.apache.org/SETTINGS/1.0.0">'
        echo '  <proxies>'
        proxy_entry http "${http_proxy:-}"
        proxy_entry https "${https_proxy:-}"
        echo '  </proxies>'
        echo '</settings>'
    } > "$HOME/.m2/settings.xml"
fi
