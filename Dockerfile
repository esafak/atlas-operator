# syntax = docker/dockerfile:1.4.1
# Copyright 2023 The Atlas Operator Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Build the manager binary
FROM golang:1.26.12-alpine3.24 AS builder
ARG TARGETOS
ARG TARGETARCH
ARG OPERATOR_VERSION

WORKDIR /workspace
# Copy the Go Modules manifests
COPY go.mod go.mod
COPY go.sum go.sum
# cache deps before building and copying source so that we don't need to re-download as much
# and so that source changes don't invalidate our downloaded layer
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    go mod download

# Copy the go source
COPY cmd/main.go cmd/main.go
COPY api/ api/
COPY internal/ internal/

RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    GOOS=${TARGETOS:-linux} GOARCH=${TARGETARCH} CGO_ENABLED=0 \
    go build -ldflags "-X 'main.version=${OPERATOR_VERSION}'" \
    -o manager cmd/main.go

FROM golang:1.26.12-trixie AS atlas
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates busybox-static && rm -rf /var/lib/apt/lists/* && mkdir -p /applets && for a in sh env echo ls test tar; do ln -s /bin/busybox /applets/$a; done && /applets/echo busybox-applets-ok && /applets/sh -c 'echo sh-ok' && /applets/env >/dev/null && /applets/ls / >/dev/null && /applets/test 1 = 1 && /applets/tar cf /dev/null /etc/os-release && mkdir -p /tmp/dpkgmeta && dpkg -s busybox-static > /tmp/dpkgmeta/busybox-static && \
    go install github.com/sigstore/cosign/v2/cmd/cosign@v2.6.3
ARG ATLAS_REPOSITORY=esafak/atlas
ARG ATLAS_RELEASE=dev
ARG ATLAS_COMMIT=7cb9d227f71215e0fdffe34076e289b551eaae23
ARG ATLAS_ASSET_BASE=https://github.com/esafak/atlas/releases/download/dev
ARG ATLAS_AMD64_SHA256=c6364f2a2485d71cc098406fef413855234a5e65a2a73934b64ff6f306177b07
ARG ATLAS_ARM64_SHA256=61c78113663d355b237206b7b5242170037ac3059e8a1fdadd9b7aa673655d50
ARG TARGETARCH
RUN set -eux; \
    case "${TARGETARCH}" in amd64) sha="${ATLAS_AMD64_SHA256}";; arm64) sha="${ATLAS_ARM64_SHA256}";; *) echo "unsupported TARGETARCH=${TARGETARCH}; Atlas publishes only amd64 and arm64" >&2; exit 1;; esac; \
    asset="atlas-linux-${TARGETARCH}"; \
    for attempt in 1 2 3 4 5; do \
      curl -fsSL --retry 2 "${ATLAS_ASSET_BASE}/${asset}" -o "/tmp/${asset}" && \
      curl -fsSL --retry 2 "${ATLAS_ASSET_BASE}/${asset}.bundle" -o "/tmp/${asset}.bundle" && break; \
      sleep $((attempt * 2)); \
    done; \
    test -s "/tmp/${asset}" || { echo "Atlas download failed after retries" >&2; exit 1; }; \
    test -s "/tmp/${asset}.bundle" || { echo "Atlas bundle download failed after retries" >&2; exit 1; }; \
    echo "${sha}  /tmp/${asset}" | sha256sum -c -; \
    /go/bin/cosign verify-blob --bundle "/tmp/${asset}.bundle" \
      --certificate-identity-regexp "^https://github\.com/${ATLAS_REPOSITORY}/\.github/workflows/cli-prerelease_oss\.yaml@refs/heads/${ATLAS_RELEASE}$" \
      --certificate-oidc-issuer https://token.actions.githubusercontent.com \
      "/tmp/${asset}"; \
    install -m 0755 "/tmp/${asset}" /usr/local/bin/atlas; \
    atlas version | grep -Fx "atlas version dev-${ATLAS_COMMIT}"; \
    rm -f /tmp/${asset} "/tmp/${asset}.bundle"

FROM gcr.io/distroless/base-debian13:nonroot
WORKDIR /
COPY --from=builder /workspace/manager .
COPY --from=atlas /usr/local/bin/atlas /usr/local/bin/atlas
# Busybox applets from the atlas stage's busybox-static package (statically
# linked; dpkg metadata copied below so Trivy tracks its version): sh/env
# for kubectl-exec diagnostics and the e2e harness, echo for atlas
# external_schema programs, ls/test for controller-exec checks, tar for
# kubectl cp (e2e harness). The applets are symlinks to /bin/busybox
# (busybox dispatches on argv[0]).
COPY --from=atlas /bin/busybox /bin/busybox
COPY --from=atlas /applets/ /usr/bin/
COPY --from=atlas /tmp/dpkgmeta/busybox-static /var/lib/dpkg/status.d/busybox-static
ENV ATLAS_KUBERNETES_OPERATOR=1 PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
USER 65532:65532
ENTRYPOINT ["/manager"]
