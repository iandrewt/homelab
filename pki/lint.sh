#!/bin/bash
# Lints the CA's certificates and CRLs with pkimetal, in a container of its own:
#   lint.sh [FILE...]               by RFC 5280, warnings and up; every one here if none is named
#   SEVERITY=info lint.sh ...       and what it only remarks on
#   PUBLIC=1 lint.sh ...            by the rules for public CAs too, which ours needn't meet
set -euo pipefail
IMAGE=ghcr.io/pkimetal/pkimetal@sha256:3f60a9ef4e9688ad8a28ad91c575577768ed1ee2c340170b9723b987b30753ec
[ $# -gt 0 ] || { shopt -s nullglob; set -- "$(dirname "$0")"/*.crt "$(dirname "$0")"/*.crl; }
[ $# -gt 0 ] || { echo "nothing to lint"; exit 0; }

container=$(docker run --detach --rm --publish 127.0.0.1::8080 "$IMAGE")
trap 'docker stop "$container" >/dev/null' EXIT
url=http://$(docker port "$container" 8080)
curl --silent --fail --retry 60 --retry-delay 1 --retry-all-errors --output /dev/null "$url/profiles"

failed=0
lint() {
    echo "== $(basename "$1"), as $3"
    found=$(curl --silent --show-error --fail --data-urlencode "b64input@-" <"$1" \
        --data "format=text&severity=${SEVERITY:-warning}&profile=$3" "$url/$2")
    [ -z "$found" ] && echo "nothing found" || echo "$found"
    ! grep -qP '\t(ERROR|FATAL|BUG)\t' <<<"$found" || failed=1
}

for file in "$@"; do
    case "$(basename "$file")" in
    *.attestation*) continue ;;
    *.crl) lint "$file" lintcrl rfc5280_arl; continue ;;
    root-*) kind=root public=tbr_root_tlsserver ;;
    *.root-*) kind=subordinate public=tbr_subordinate_tlsserver_internal_constrained ;;
    *) kind=leaf_tlsserver public=tbr_leaf_tlsserver_dv ;;
    esac
    lint "$file" lintcert "rfc5280_$kind"
    [ -z "${PUBLIC:-}" ] || lint "$file" lintcert "$public"
done
exit "$failed"
