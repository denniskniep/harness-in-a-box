FROM openshell-sandbox-base

# Amazon Corretto 25 (LTS) JDK — official Corretto "latest" tarball for this major
# version. Installed under the sandbox user's home dir (not /usr/local) so cacerts
# and everything else is user-owned from extraction onward — no root/chown dance
# needed for the runtime CA import in pre-entrypoint.sh. Base image already ends on
# USER 1000, so this (and the Maven install below) run as that user natively.
RUN curl -fsSL https://corretto.aws/downloads/latest/amazon-corretto-25-x64-linux-jdk.tar.gz -o /tmp/corretto.tar.gz && \
    mkdir -p /sandbox/corretto-25 && \
    tar -xzf /tmp/corretto.tar.gz -C /sandbox/corretto-25 --strip-components=1 && \
    rm /tmp/corretto.tar.gz && \
    mkdir -p /sandbox/.local/bin && \
    ln -s /sandbox/corretto-25/bin/java /sandbox/.local/bin/java && \
    ln -s /sandbox/corretto-25/bin/javac /sandbox/.local/bin/javac && \
    ln -s /sandbox/corretto-25/bin/keytool /sandbox/.local/bin/keytool

ENV JAVA_HOME=/sandbox/corretto-25

# Eclipse JDT.LS (Java language server) for the official jdtls-lsp plugin.
# The "latest" snapshot tarball tar-extracts to config_linux/, plugins/, etc.
ENV JDTLS_HOME=/sandbox/jdtls
RUN mkdir -p "$JDTLS_HOME" && \
    curl -fsSL https://download.eclipse.org/jdtls/snapshots/jdt-language-server-latest.tar.gz -o /tmp/jdtls.tar.gz && \
    tar -xzf /tmp/jdtls.tar.gz -C "$JDTLS_HOME" && \
    rm /tmp/jdtls.tar.gz && \
    printf '#!/usr/bin/env bash\nmkdir -p "${JDTLS_DATA_DIR:-$HOME/.cache/jdtls-workspace}"\nexec %s/bin/java -Declipse.application=org.eclipse.jdt.ls.core.id1 -Dosgi.bundles.defaultStartLevel=4 -Declipse.product=org.eclipse.jdt.ls.core.product -Xmx1G --add-modules=ALL-SYSTEM --add-opens java.base/java.util=ALL-UNNAMED --add-opens java.base/java.lang=ALL-UNNAMED -jar %s/plugins/org.eclipse.equinox.launcher_*.jar -configuration %s/config_linux -data "${JDTLS_DATA_DIR:-$HOME/.cache/jdtls-workspace}" "$@"\n' \
        "$JAVA_HOME" "$JDTLS_HOME" "$JDTLS_HOME" > /sandbox/.local/bin/jdtls && \
    chmod +x /sandbox/.local/bin/jdtls

# Apache Maven — official binary tarball from dlcdn.apache.org.
ENV MAVEN_VERSION=3.9.16
RUN curl -fsSL https://dlcdn.apache.org/maven/maven-3/${MAVEN_VERSION}/binaries/apache-maven-${MAVEN_VERSION}-bin.tar.gz -o /tmp/maven.tar.gz && \
    tar -C /sandbox -xzf /tmp/maven.tar.gz && \
    rm /tmp/maven.tar.gz && \
    ln -s /sandbox/apache-maven-${MAVEN_VERSION}/bin/mvn /sandbox/.local/bin/mvn

# crap4java (CRAP score, https://github.com/unclebob/crap4java) -- no prebuilt
# release or Maven Central artifact, so build the jar from source at image build
# time. Invoked via the absolute Maven path since /sandbox/.local/bin isn't on
# PATH for RUN steps (only added to it interactively via .bashrc). Pinned to an
# audited commit (main HEAD as of 2026-03-13, "Refresh Java tool READMEs") --
# a full (non --depth 1) clone so the pinned SHA stays checkout-able as the
# upstream branch moves; bump deliberately when upgrading.
RUN git clone https://github.com/unclebob/crap4java.git /tmp/crap4java && \
    cd /tmp/crap4java && \
    git checkout 69b561209f130ece728f19b0001e90df5a117c3a && \
    /sandbox/apache-maven-${MAVEN_VERSION}/bin/mvn -q -f /tmp/crap4java/pom.xml -DskipTests package && \
    mkdir -p /sandbox/.local/lib && \
    cp /tmp/crap4java/target/crap4java-*.jar /sandbox/.local/lib/crap4java.jar && \
    rm -rf /tmp/crap4java && \
    printf '#!/usr/bin/env bash\nexec java -jar /sandbox/.local/lib/crap4java.jar "$@"\n' > /sandbox/.local/bin/crap4java && \
    chmod +x /sandbox/.local/bin/crap4java

# SpotBugs + FindSecBugs (bytecode-level bug/security-pattern scanner, the Java
# analog of gosec) -- installed as a standalone CLI tarball rather than a
# Maven/Gradle plugin, so it works regardless of the target project's build
# file. FindSecBugs (security-specific bug patterns) is loaded explicitly via
# -pluginList at scan time rather than relying on plugins/-dir auto-discovery,
# which isn't documented SpotBugs CLI behavior.
ENV SPOTBUGS_VERSION=4.10.4
ENV FINDSECBUGS_VERSION=1.14.0
ENV SPOTBUGS_HOME=/sandbox/spotbugs-${SPOTBUGS_VERSION}
RUN curl -fsSL https://github.com/spotbugs/spotbugs/releases/download/${SPOTBUGS_VERSION}/spotbugs-${SPOTBUGS_VERSION}.tgz -o /tmp/spotbugs.tgz && \
    tar -C /sandbox -xzf /tmp/spotbugs.tgz && \
    rm /tmp/spotbugs.tgz && \
    mkdir -p "$SPOTBUGS_HOME/plugins" && \
    curl -fsSL "https://search.maven.org/remotecontent?filepath=com/h3xstream/findsecbugs/findsecbugs-plugin/${FINDSECBUGS_VERSION}/findsecbugs-plugin-${FINDSECBUGS_VERSION}.jar" \
        -o "$SPOTBUGS_HOME/plugins/findsecbugs-plugin-${FINDSECBUGS_VERSION}.jar" && \
    printf '#!/usr/bin/env bash\nexec java -jar %s/lib/spotbugs.jar "$@"\n' "$SPOTBUGS_HOME" > /sandbox/.local/bin/spotbugs && \
    chmod +x /sandbox/.local/bin/spotbugs

COPY --chown=1000:1000 hooks/quality-defer-lib-java.sh /sandbox/.claude/hooks/quality-defer-lib-java.sh
COPY --chown=1000:1000 hooks/crap4java-check.sh /sandbox/.claude/hooks/crap4java-check.sh
COPY --chown=1000:1000 hooks/semgrep-java-check.sh /sandbox/.claude/hooks/semgrep-java-check.sh
COPY --chown=1000:1000 hooks/spotbugs-check.sh /sandbox/.claude/hooks/spotbugs-check.sh
COPY --chown=1000:1000 hooks/pitest-check.sh /sandbox/.claude/hooks/pitest-check.sh

RUN /sandbox/.local/bin/claude plugin install jdtls-lsp@claude-plugins-official
