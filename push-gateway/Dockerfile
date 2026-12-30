# Multi-stage build for BitChat zero-knowledge APNs push gateway on Linux (Fly.io).
# Build context must be the repository root (so localPackages/BitSecp256k1 is available):
#   fly deploy . --config push-gateway/fly.toml --dockerfile push-gateway/Dockerfile

FROM swift:6.3-noble@sha256:d537278870c89bf370127584b7953f11885b9255b64970e681f7473a7cebfbc6 AS build
WORKDIR /src

RUN apt-get update \
    && apt-get install -y --no-install-recommends libsqlite3-dev pkg-config \
    && rm -rf /var/lib/apt/lists/*

# Copy only the local secp256k1 package and push-gateway sources.
COPY localPackages/BitSecp256k1 /src/localPackages/BitSecp256k1
COPY push-gateway /src/push-gateway

WORKDIR /src/push-gateway
RUN swift build -c release

FROM swift:6.3-noble-slim@sha256:07f776ee9904006ebcca20dacbda38563d09df85e54b119b8e645ee49a801be2
WORKDIR /app

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libsqlite3-0 \
    && rm -rf /var/lib/apt/lists/* \
    && command -v setpriv >/dev/null \
    && useradd --system --user-group --create-home --shell /usr/sbin/nologin bitchat \
    && mkdir -p /data \
    && chown -R bitchat:bitchat /app /data \
    && chmod 0700 /data

COPY --from=build --chown=bitchat:bitchat /src/push-gateway/.build/release/bitchat-push-gateway /app/bitchat-push-gateway
COPY --chmod=0755 push-gateway/entrypoint.sh /app/entrypoint.sh

ENV PORT=8787
ENV PUSH_DATA_PATH=/data/registrations.json
EXPOSE 8787

# Fly mounts persistent /data volumes with the volume's existing ownership (root:root
# on volumes created before non-root hardening). entrypoint.sh fixes /data ownership
# and immediately drops privileges via `exec setpriv` to run as `bitchat` (PID 1).
ENTRYPOINT ["/app/entrypoint.sh"]
CMD ["/app/bitchat-push-gateway"]
