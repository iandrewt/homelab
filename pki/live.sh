#!/bin/sh
# Builds the system a ceremony runs on, the same bytes anywhere, and prints its checksum: live.sh DIR
set -eu
[ $# -eq 1 ] || { sed -n '2p' "$0"; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1"
out=$(cd "$1" && pwd)

builder=$(docker build --quiet --file "$here/../images/Containerfile" "$here/../images")
# mkosi puts its tools beside its configuration, so it works on a copy
docker run --rm --privileged --volume "$here:/pki:ro" --volume "$out:/out" "$builder" sh -euc '
    cp -r /pki /build
    mkdir -p /work /out/packages
    mkosi --directory /build/live --output-directory /work --package-cache-directory /out/packages --force build
    cp /work/ceremony.raw /out/'
cd "$out"
sha256sum ceremony.raw
wc -c ceremony.raw
