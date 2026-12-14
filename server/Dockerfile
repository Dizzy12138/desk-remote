# Build from repository root:
#   docker build -f server/Dockerfile -t desk-remote-server:1.0.1 .
ARG NODE_IMAGE=node:22.13.1-alpine3.21
FROM ${NODE_IMAGE} AS deps
WORKDIR /app/server
COPY server/package.json server/package-lock.json ./
RUN npm ci --omit=dev && npm cache clean --force

FROM ${NODE_IMAGE}
LABEL org.opencontainers.image.title="desk-remote-server" \
      org.opencontainers.image.version="1.0.1"
# sqlite: Headscale online backups; age: public-key backup encryption (scripts/backup-db.sh).
RUN apk add --no-cache bash postgresql17-client openssl aws-cli curl sqlite age \
    && addgroup -g 101 -S desk && adduser -u 100 -S -G desk desk
WORKDIR /app/server

COPY --from=deps /app/server/node_modules ./node_modules
COPY assets/desk-remote-mark.png /app/assets/desk-remote-mark.png
COPY scripts/backup-db.sh scripts/restore-db.sh /app/scripts/
COPY server/package.json server/server.mjs server/stun.mjs server/openapi.json ./
COPY server/migrations ./migrations
COPY server/src ./src
COPY server/web ./web

RUN chmod +x /app/scripts/backup-db.sh /app/scripts/restore-db.sh \
    && chown -R 100:101 /app

USER 100:101
ENV NODE_ENV=production \
    DESK_BIND=0.0.0.0 \
    DESK_PORT=8787
EXPOSE 8787

HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
  CMD curl -fsS http://127.0.0.1:8787/healthz >/dev/null || exit 1

CMD ["node", "server.mjs"]
