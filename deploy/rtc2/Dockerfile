FROM ghcr.io/dizzy12138/desk-remote-server@sha256:2e0d2bee83d3b25b7a10740b552de9e8ca105ea6642a1516eba8f819cc174d68
LABEL org.opencontainers.image.title="desk-rtc2-lab" org.opencontainers.image.version="2.0.0-test"
WORKDIR /app/server
USER root
COPY --chown=100:101 server/package.json server/package-lock.json server/server.mjs server/stun.mjs server/openapi.json ./
RUN node -e 'const a=require("./node_modules/.package-lock.json").packages,b=require("./package-lock.json").packages; for(const k in b) if(k&&!b[k].dev&&(a[k]?.version!==b[k].version||a[k]?.integrity!==b[k].integrity))throw Error(k)' && rm -rf src web migrations
COPY --chown=100:101 server/src ./src
COPY --chown=100:101 server/migrations ./migrations
COPY --chown=100:101 server/web ./web
COPY --chown=100:101 assets/desk-remote-mark.png /app/assets/
USER 100:101
CMD ["node","server.mjs"]
