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

# The root made again: what it signed is good under either, and its record of what it revoked is kept
cp root-a.crt before.crt
ceremony "y\n$pin" a root
expect "a root made again is another certificate" different "$(cmp -s before.crt root-a.crt && echo same || echo different)"
for root in before root-a; do
    expect "$root, host" accepted "$(verdict host "$root.crt" server-au1-01.root-a.crt)"
    expect "$root, other-domain" refused "$(verdict other-domain "$root.crt" server-au1-01.root-a.crt)"
done
cp root-b.crt b.crt && cp before.crt root-b.crt
printf 'y\n%b' "$pin" | SOFTHSM2_CONF="$work/token-b.conf" setsid --wait ./ceremony.sh b root >log 2>&1 && again=made || again=refused
expect "another key's, by the wrong token" refused "$again"
mv b.crt root-b.crt

revoked() { openssl verify -crl_check -CAfile "root-$1.crt" -CRLfile "root-$1.crl" "server-au1-01.root-$1.crt" 2>&1 || true; }
expect "before it's revoked" 0 "$(revoked a | grep -c 'certificate revoked')"
ceremony "y\n$pin" a revoke server-au1-01.root-a.crt
ceremony "$pin" a crl
expect "revoked at root a" 1 "$(revoked a | grep -c 'certificate revoked')"
expect "not at root b" "server-au1-01.root-b.crt: OK" "$(revoked b)"
ceremony "y\n$pin" a root
expect "still revoked, once root a is made again" 1 "$(revoked a | grep -c 'certificate revoked')"

[ ! -d /out ] || cp root-?.crt root-?.crl server-au1-01.root-?.crt /out
exit "$failed"
