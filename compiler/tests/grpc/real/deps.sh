#!/usr/bin/env bash
# Fetches a real gRPC implementation for the `grpc` step to test against: grpc-go, connect-go for its gRPC-Web client, protobuf-go's and grpc-go's protoc plugins, and grpcurl, at the
# versions go.mod and go.sum pin, into build/grpc-go and nowhere else. Run it once; the step skips that part, saying so, until it has been. It needs `go`
# (1.26 or later, as grpc-go 1.85 asks) and reaches only the Go module proxy and its checksum database. `protoc` is needed by the step, not here.
#
#   tests/grpc/real/deps.sh
set -euo pipefail
cd "$(dirname "$0")"
out="$(cd ../../.. && pwd)/build/grpc-go"
# What's here when it's done, so the step can tell an old fetch from this one.
TAG="grpc v1.85.0, connect v1.21.1, protobuf v1.36.12, protoc-gen-go-grpc v1.6.2, grpcurl v1.9.4"

if [ -x "$out/bin/grpcurl" ] && [ -x "$out/bin/protoc-gen-go" ] && [ -x "$out/bin/protoc-gen-go-grpc" ] && [ "$(cat "$out/tag" 2>/dev/null)" = "$TAG" ]; then
  echo "build/grpc-go already has $TAG"
  exit 0
fi
mkdir -p "$out"
# Everything Go keeps goes under build/grpc-go, and nothing of this user's own Go settings is read. Only the proxy is asked, never a repository
# directly, and what it gives is checked against go.sum.
export GOENV=off GOTOOLCHAIN=local GOFLAGS=-modcacherw GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org GOPRIVATE= GONOSUMDB= GONOPROXY=
export GOPATH="$out/gopath" GOMODCACHE="$out/gopath/pkg/mod" GOCACHE="$out/cache" GOBIN="$out/bin"
go mod download
go install tool
echo "$TAG" >"$out/tag"
echo "fetched $TAG into build/grpc-go ($(du -sh "$out" | cut -f1))"
