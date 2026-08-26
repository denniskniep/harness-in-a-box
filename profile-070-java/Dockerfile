FROM openshell-sandbox-base

# Amazon Corretto 21 (LTS) JDK — official Corretto "latest" tarball for this major
# version. Installed under the sandbox user's home dir (not /usr/local) so cacerts
# and everything else is user-owned from extraction onward — no root/chown dance
# needed for the runtime CA import in pre-entrypoint.sh. Base image already ends on
# USER 1000, so this (and the Maven install below) run as that user natively.
RUN curl -fsSL https://corretto.aws/downloads/latest/amazon-corretto-21-x64-linux-jdk.tar.gz -o /tmp/corretto.tar.gz && \
    mkdir -p /sandbox/corretto-21 && \
    tar -xzf /tmp/corretto.tar.gz -C /sandbox/corretto-21 --strip-components=1 && \
    rm /tmp/corretto.tar.gz && \
    mkdir -p /sandbox/.local/bin && \
    ln -s /sandbox/corretto-21/bin/java /sandbox/.local/bin/java && \
    ln -s /sandbox/corretto-21/bin/javac /sandbox/.local/bin/javac && \
    ln -s /sandbox/corretto-21/bin/keytool /sandbox/.local/bin/keytool

ENV JAVA_HOME=/sandbox/corretto-21

# Apache Maven — official binary tarball from dlcdn.apache.org.
ENV MAVEN_VERSION=3.9.16
RUN curl -fsSL https://dlcdn.apache.org/maven/maven-3/${MAVEN_VERSION}/binaries/apache-maven-${MAVEN_VERSION}-bin.tar.gz -o /tmp/maven.tar.gz && \
    tar -C /sandbox -xzf /tmp/maven.tar.gz && \
    rm /tmp/maven.tar.gz && \
    ln -s /sandbox/apache-maven-${MAVEN_VERSION}/bin/mvn /sandbox/.local/bin/mvn
