# Multi-stage build for BitChat zero-knowledge APNs push gateway on Linux (Fly.io).
# Build context must be the repository root (so localPackages/BitSecp256k1 is available):
#   fly deploy . --config push-gateway/fly.toml --dockerfile push-gateway/Dockerfile

FROM swift:6.0-noble AS build
WORKDIR /src

# Copy only the local secp256k1 package and push-gateway sources.
COPY localPackages/BitSecp256k1 /src/localPackages/BitSecp256k1
COPY push-gateway /src/push-gateway

WORKDIR /src/push-gateway
RUN swift build -c release

FROM swift:6.0-noble-slim
WORKDIR /app

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY --from=build /src/push-gateway/.build/release/bitchat-push-gateway /app/bitchat-push-gateway

ENV PORT=8787
ENV PUSH_DATA_PATH=/data/registrations.json
EXPOSE 8787

CMD ["/app/bitchat-push-gateway"]
