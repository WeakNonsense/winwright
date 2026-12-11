# syntax=docker/dockerfile:1

ARG UPSTREAM_IMAGE=ghcr.io/dockur/windows
ARG UPSTREAM_VERSION=6.06

FROM ${UPSTREAM_IMAGE}:${UPSTREAM_VERSION}

ARG UPSTREAM_IMAGE
ARG UPSTREAM_VERSION

LABEL org.opencontainers.image.title="winwright" \
      org.opencontainers.image.description="Containerized Windows runtime for automated workloads" \
      org.opencontainers.image.source="https://github.com/WeakNonsense/winwright" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.base.name="${UPSTREAM_IMAGE}:${UPSTREAM_VERSION}"

COPY --chmod=755 scripts/entrypoint.sh /usr/local/bin/winwright-entrypoint

ENTRYPOINT ["/usr/bin/tini", "-s", "/usr/local/bin/winwright-entrypoint"]
