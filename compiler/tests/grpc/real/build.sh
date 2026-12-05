#!/usr/bin/env bash
# Builds the grpc-go programs here into build/grpc-go/work/bin, offline, from what deps.sh fetched: the code protoc makes of tests/grpc/cases goes
# beside a copy of these sources, so nothing is written here. Go's own cache keeps the build, so a second run takes a second or two.
set -euo pipefail
cd "$(dirname "$0")"
here=$PWD
out="$(cd ../../.. && pwd)/build/grpc-go"
work="$out/work"
export GOENV=off GOTOOLCHAIN=local GOFLAGS=-modcacherw GOPROXY=off GOSUMDB=off
export GOPATH="$out/gopath" GOMODCACHE="$out/gopath/pkg/mod" GOCACHE="$out/cache" GOBIN="$out/bin"
mkdir -p "$work"
rm -rf "$work/pb" "$work/client" "$work/server" "$work/check" "$work/web"
cp go.mod go.sum "$work/"
cp -r client server check web "$work/"
# protoc's own copy of the well-known types, which the Go code for them names.
include="$(dirname "$(dirname "$(command -v protoc)")")/include"
cases="$here/../cases"
maps=()
for f in billing shapes interop; do maps+=("M$f.proto=interop/pb/${f}pb"); done
go_opts=(--go_opt=module=interop --go-grpc_opt=module=interop)
for m in "${maps[@]}"; do go_opts+=("--go_opt=$m" "--go-grpc_opt=$m"); done
PATH="$out/bin:$PATH" protoc -I "$cases" -I "$include" --go_out="$work" --go-grpc_out="$work" "${go_opts[@]}" billing.proto shapes.proto interop.proto
# What protoc makes of the same files, for the descriptors reflection serves to be checked against.
protoc -I "$cases" -I "$include" --include_imports -o "$work/cases.pb" interop.proto
cd "$work"
go build -o bin/ ./...
