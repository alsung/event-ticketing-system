# Build context is ./services (not this directory), because every service go.mod
# carries a `replace ... => ../pkg` directive pointing at the shared module. With
# a per-service context that path sits outside the build and `go mod download`
# cannot resolve it.
# Build on the runner's own architecture and cross-compile for the target
# (amd64 locally, arm64 for the Graviton nodes on AWS). Go cross-compiles
# natively, which is far faster than building under QEMU emulation.
FROM --platform=$BUILDPLATFORM golang:1.25 AS builder
ARG TARGETOS=linux
ARG TARGETARCH

WORKDIR /src
COPY pkg/ ./pkg/
COPY user-service/ ./user-service/

WORKDIR /src/user-service
RUN go mod download
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -o /out/user-service ./cmd/main.go

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=builder /out/user-service /user-service
EXPOSE 8081
# The runtime image is distroless: no shell, no curl. The binary probes itself.
HEALTHCHECK --interval=10s --timeout=5s --start-period=15s --retries=3 \
    CMD ["/user-service", "-healthcheck"]

ENTRYPOINT ["/user-service"]
