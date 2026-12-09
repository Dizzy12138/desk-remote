# Self-built Tailscale DERP relay (derper) pinned to the same Tailscale release as the tailscaled
# verify-clients sidecar in deploy/k8s/base/derp-deployment.yaml.
#
# Build from repository root:
#   docker build -f deploy/derper/Dockerfile -t ghcr.io/dizzy12138/desk-remote-derper:1.78.1 deploy/derper
#
# The runtime image runs as the distroless non-root user (65532). derper needs a writable key file
# path (-c); the Kubernetes manifest mounts an emptyDir at /var/lib/derper for it.
ARG GO_IMAGE=golang:1.23.4-alpine3.21
ARG RUNTIME_IMAGE=gcr.io/distroless/static-debian12:nonroot

FROM ${GO_IMAGE} AS build
ARG DERPER_VERSION=v1.78.1
ENV CGO_ENABLED=0 \
    GOFLAGS=-trimpath
RUN go install -ldflags="-s -w" "tailscale.com/cmd/derper@${DERPER_VERSION}"

FROM ${RUNTIME_IMAGE}
ARG DERPER_VERSION=v1.78.1
LABEL org.opencontainers.image.title="desk-remote-derper" \
      org.opencontainers.image.description="Tailscale DERP relay (tailscale.com/cmd/derper ${DERPER_VERSION}) for Desk Remote" \
      org.opencontainers.image.source="https://github.com/dizzy12138/desk-remote" \
      org.opencontainers.image.licenses="BSD-3-Clause" \
      org.opencontainers.image.version="${DERPER_VERSION}"
COPY --from=build /go/bin/derper /usr/local/bin/derper
USER 65532:65532
EXPOSE 8443/tcp 3478/udp
ENTRYPOINT ["/usr/local/bin/derper"]
# Plain HTTP on :8443 (TLS is terminated by the ingress controller), STUN on UDP 3478.
CMD ["-a=:8443", "-http-port=-1", "-stun-port=3478", "-c=/var/lib/derper/derper.key"]
