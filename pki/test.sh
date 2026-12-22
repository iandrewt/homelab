#!/bin/bash
# The ceremony with software tokens for the YubiKeys, and what each root's chain must accept and refuse:
#   docker run --rm --volume ./pki:/pki:ro --volume DIR:/out debian:trixie /pki/test.sh
# DIR gets the certificates and CRLs, for lint.sh
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
{ apt-get update && apt-get install --yes --no-install-recommends opensc openssl pkcs11-provider softhsm2; } >/dev/null 2>&1
export PKCS11_MODULE=/usr/lib/softhsm/libsofthsm2.so
work=$(mktemp -d)
cp /pki/ceremony.sh /pki/openssl.cnf "$work"
cd "$work"

failed=0
expect() {
    if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAILED: $1: expected $2, got $3"; failed=1; fi
}

# ceremony ANSWERS ARGS...: a token asks for its PIN at every signature, as a YubiKey does
ceremony() {
    export SOFTHSM2_CONF="$work/token-$2.conf"
    printf '%b' "$1" | setsid --wait ./ceremony.sh "${@:2}" >log 2>&1 || { cat log; exit 1; }
}
pin='123456\n123456\n'

# leaf NAME CA KEY SAN USAGE
leaf() {
    printf '%s\n' "subjectAltName = $4" "extendedKeyUsage = $5" "authorityKeyIdentifier = keyid" >leaf.ext
    openssl x509 -req -in leaf.csr -CA "$2" -CAkey "$3" -days 30 -extfile leaf.ext -out "$1.crt" 2>/dev/null
}

# verdict LEAF ROOT INTERMEDIATE [ARGS...]
verdict() {
    if openssl verify -x509_strict -purpose sslserver -CAfile "$2" -untrusted "$3" "${@:4}" "$1.crt" >/dev/null 2>&1
    then echo accepted; else echo refused; fi
}

key() { openssl genpkey -algorithm EC -pkeyopt "ec_paramgen_curve:$2" -out "$1.key" 2>/dev/null; }

key server-au1-01 P-384
openssl req -new -key server-au1-01.key -subj "/C=AU/O=Test/CN=Test Server CA" -out server-au1-01.csr
key leaf P-256
openssl req -new -key leaf.key -subj "/CN=leaf" -out leaf.csr

for root in a b; do
    mkdir "token-$root"
    echo "directories.tokendir = $work/token-$root" >"token-$root.conf"
    export SOFTHSM2_CONF="$work/token-$root.conf"
    softhsm2-util --init-token --free --label "$root" --pin 123456 --so-pin 12345678 >/dev/null
    pkcs11-tool --module "$PKCS11_MODULE" --login --pin 123456 --keypairgen --key-type EC:secp384r1 --id 02 \
        --always-auth >/dev/null 2>&1
    ceremony "$pin" "$root" root
    ceremony "y\n$pin" "$root" sign server-au1-01
    ceremony "$pin" "$root" crl
done

leaf host server-au1-01.root-a.crt server-au1-01.key DNS:yggdrasil.alfheim.infra.titmuss.zone serverAuth
leaf cluster server-au1-01.root-a.crt server-au1-01.key DNS:web.apps.shared.k8s.au1.sys.titmuss.zone serverAuth
leaf public-name server-au1-01.root-a.crt server-au1-01.key DNS:www.titmuss.zone serverAuth
leaf house server-au1-01.root-a.crt server-au1-01.key DNS:www.titmuss.house serverAuth
leaf other-domain server-au1-01.root-a.crt server-au1-01.key DNS:www.example.com serverAuth
leaf address server-au1-01.root-a.crt server-au1-01.key IP:10.0.0.1 serverAuth
leaf address6 server-au1-01.root-a.crt server-au1-01.key IP:fd00::1 serverAuth
leaf uri server-au1-01.root-a.crt server-au1-01.key URI:spiffe://titmuss.zone/x serverAuth
leaf email server-au1-01.root-a.crt server-au1-01.key email:a@titmuss.zone serverAuth
leaf client server-au1-01.root-a.crt server-au1-01.key DNS:a.infra.titmuss.zone clientAuth
for root in a b; do
    for name in host cluster; do
        expect "root $root, $name" accepted "$(verdict "$name" "root-$root.crt" "server-au1-01.root-$root.crt")"
    done
    for name in public-name house other-domain address address6 uri email client; do
        expect "root $root, $name" refused "$(verdict "$name" "root-$root.crt" "server-au1-01.root-$root.crt")"
    done
done

# A root's own names, below an intermediate that states none
export ROOT=a
key soft P-384
openssl req -x509 -new -key soft.key -config openssl.cnf -extensions root -subj "/CN=soft root" -days 30 -out soft.crt
key any P-384
openssl req -new -key any.key -subj "/CN=any" -out any.csr
printf '%s\n' "basicConstraints = critical, CA:true" "keyUsage = critical, keyCertSign" \
    "subjectKeyIdentifier = hash" "authorityKeyIdentifier = keyid" >any.ext
openssl x509 -req -in any.csr -CA soft.crt -CAkey soft.key -days 30 -extfile any.ext -out any.crt 2>/dev/null
leaf ours any.crt any.key DNS:www.titmuss.house serverAuth
leaf private any.crt any.key IP:10.0.0.1 serverAuth
leaf theirs any.crt any.key DNS:www.example.com serverAuth
leaf public any.crt any.key IP:192.0.2.1 serverAuth
leaf public6 any.crt any.key IP:2001:db8::1 serverAuth
for name in ours private; do expect "a root alone, $name" accepted "$(verdict "$name" soft.crt any.crt)"; done
for name in theirs public public6; do expect "a root alone, $name" refused "$(verdict "$name" soft.crt any.crt)"; done

revoked() { openssl verify -crl_check -CAfile "root-$1.crt" -CRLfile "root-$1.crl" "server-au1-01.root-$1.crt" 2>&1 || true; }
expect "before it's revoked" 0 "$(revoked a | grep -c 'certificate revoked')"
ceremony "y\n$pin" a revoke server-au1-01.root-a.crt
ceremony "$pin" a crl
expect "revoked at root a" 1 "$(revoked a | grep -c 'certificate revoked')"
expect "not at root b" "server-au1-01.root-b.crt: OK" "$(revoked b)"

[ ! -d /out ] || cp root-?.crt root-?.crl server-au1-01.root-?.crt /out
exit "$failed"
