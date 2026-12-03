# OpenCode control-plane image for OpenShift (skills and config baked at build time).
#
# Build context MUST be the repository root (not container/), e.g.:
#   docker build -f container/Dockerfile -t sdlc-opencode:ci .
#   ./container/build.sh
#
# OpenShift runs as an arbitrary UID in group 0. Writable paths are owned
# 1001:0 with g+rwX so any UID in the root group can create logs/cache.
FROM ghcr.io/anomalyco/opencode:latest

USER root
# gcompat: official oc/kubectl / many release binaries are glibc; Alpine is musl.
# openjdk17 + maven: adapt-plan apply runs `mvn verify` (Acme apps target 1.8;
# JDK 17 matches PaC ubi9/openjdk-17 and can compile --release 8).
RUN apk add --no-cache \
      git openssh-client ca-certificates python3 curl tar gcompat \
      openjdk17-jdk maven \
  && ARCH="$(uname -m)" \
  && case "${ARCH}" in \
       x86_64) OC_SUFFIX="" ;; \
       aarch64) OC_SUFFIX="-arm64" ;; \
       *) echo "unsupported arch ${ARCH}"; exit 1 ;; \
     esac \
  && curl -fsSL -o /tmp/oc.tgz \
       "https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/openshift-client-linux${OC_SUFFIX}.tar.gz" \
  && tar -C /usr/local/bin -xzf /tmp/oc.tgz oc kubectl \
  && rm -f /tmp/oc.tgz \
  && oc version --client \
  # RGCTL_INSTALL_DIR must be set on the `sh` side of the pipe (not only curl).
  && curl -fsSL https://rgctl.io/install.sh | RGCTL_INSTALL_DIR=/usr/local/bin sh \
  && test -x /usr/local/bin/rgctl && /usr/local/bin/rgctl --version \
  && JAVA_HOME="$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")" \
  && test -d "${JAVA_HOME}" \
  && ln -sfn "${JAVA_HOME}" /usr/lib/jvm/default-jvm \
  && java -version \
  && javac -version \
  && mvn -version \
  && mkdir -p /usr/local/libexec /app /tmp/opencode/log \
  && cp /usr/local/bin/rgctl /usr/local/libexec/rgctl \
  && chown -R 1001:0 /app /tmp/opencode \
  && chmod -R g+rwX /app /tmp/opencode \
  && chmod 1777 /tmp

WORKDIR /app

COPY --chown=1001:0 opencode.json /app/opencode.json
COPY --chown=1001:0 .opencode /app/.opencode
COPY --chown=1001:0 scripts /app/scripts
# Prefer remiq wrapper so discover/vuln always get limits / --strict-reachability.
RUN if [ -f /app/scripts/rgctl-wrapper.sh ]; then \
      ln -sf /app/scripts/rgctl-wrapper.sh /usr/local/bin/rgctl; \
      chmod 755 /app/scripts/rgctl-wrapper.sh; \
    fi

EXPOSE 4096

ENV OPENCODE_HOSTNAME=0.0.0.0
ENV OPENCODE_PORT=4096
# Ephemeral runtime state; works with an emptyDir on /tmp in OpenShift.
ENV HOME=/tmp
ENV XDG_DATA_HOME=/tmp
ENV XDG_CACHE_HOME=/tmp
ENV XDG_CONFIG_HOME=/tmp
# Alpine openjdk17 path varies by arch; default-jvm symlink set at build time.
ENV JAVA_HOME=/usr/lib/jvm/default-jvm
ENV PATH="/usr/lib/jvm/default-jvm/bin:${PATH}"
ENV MAVEN_OPTS="-Dmaven.repo.local=/tmp/.m2/repository"
ENV MAVEN_CONFIG=/tmp/.m2

# Secrets (LLM keys, GITLAB_USERNAME/PASSWORD, derived GITLAB_PAT, OPENCODE_SERVER_PASSWORD) at runtime.
USER 1001
# --print-logs: agent/session activity to container stderr (oc logs). File log still at $XDG_DATA_HOME/opencode/log/.
ENTRYPOINT ["opencode", "serve", "--hostname", "0.0.0.0", "--port", "4096", "--print-logs", "--log-level", "INFO"]
