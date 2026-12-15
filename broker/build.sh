#!/usr/bin/env bash
# A broker release: each function's zip and SBOM, the same wherever they're built, and release.json pinning the
# zips, as tofu/security/aws/approvals reads them. Usage: build.sh <version> <directory>
set -euo pipefail

version=$1
mkdir -p "$2"
out=$(realpath "$2")
cd "$(dirname "$0")"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Go's own toolchain at go.mod's version, since a distribution's may build otherwise (Arch's leaves out DWARF 5)
export GOTOOLCHAIN=go$(sed -n 's/^go //p' go.mod)
export CGO_ENABLED=0 GOOS=linux GOARCH=arm64 GOFLAGS=-mod=readonly TZ=UTC
# Built for here, and run with the target's GOOS and GOARCH, which its purls name
env -u GOOS -u GOARCH go build -trimpath -o "$work/cyclonedx-gomod" github.com/CycloneDX/cyclonedx-gomod/cmd/cyclonedx-gomod
release=$(jq -n --arg version "$version" '{version: $version}')
for function in front executor; do
  mkdir "$work/$function"
  go build -trimpath -buildvcs=false -tags lambda.norpc -ldflags='-s -w -buildid=' \
    -o "$work/$function/bootstrap" "./cmd/$function"
  chmod 0755 "$work/$function/bootstrap"
  # What the binary says it was built from, the standard library included, its serial a UUIDv8 of the binary's
  # digest, which attest requires and a rebuild repeats. The tool's own hashes differ by where it was built
  digest=$(sha256sum "$work/$function/bootstrap" | cut -c1-32)
  serial=${digest:0:8}-${digest:8:4}-8${digest:13:3}-$(printf %x $((0x${digest:16:1} & 3 | 8)))${digest:17:3}-${digest:20:12}
  "$work/cyclonedx-gomod" bin -json -std -serial "urn:uuid:$serial" -notimestamp -version "$version" \
    "$work/$function/bootstrap" | jq 'del(.metadata.tools[].hashes)' >"$out/$function.cdx.json"
  # zip's earliest time, so the archive holds none of the build's
  touch -d @315532800 "$work/$function/bootstrap"
  rm -f "$out/$function.zip"
  (cd "$work/$function" && zip -q -X "$out/$function.zip" bootstrap)
  release=$(jq --arg function "$function" --arg sum "$(sha256sum "$out/$function.zip" | cut -d' ' -f1)" \
    '.[$function] = $sum' <<<"$release")
done
jq . <<<"$release" >"$out/release.json"
