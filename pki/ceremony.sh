#!/bin/sh
# What a root of the private CA signs, its key in a YubiKey's signature slot (9c). What it writes is public,
# but for the attestation:
#   ceremony.sh a key               a new key, on a YubiKey whose PIV is as it left the factory
#   ceremony.sh a root              the root's own certificate, to the end of 2030
#   ceremony.sh a sign CA           CA.csr, as CA.root-a.crt, for 18 months: server-au1-01 is the Server CA's
#   ceremony.sh a revoke FILE       a certificate it signed, in its next CRL
#   ceremony.sh a crl               its CRL, for 18 months
set -eu
cd "$(dirname "$0")"

export ROOT="$1" OPENSSL_CONF="$PWD/openssl.cnf"
export PKCS11_MODULE="${PKCS11_MODULE:-/usr/lib/x86_64-linux-gnu/libykcs11.so}"
KEY="pkcs11:id=%02;type=private"
END=20301231235959Z
DAYS=548
NAME="${NAME:-Titmuss Homelab Root}"
upper=$(printf %s "$ROOT" | tr "[:lower:]" "[:upper:]")

confirm() {
    printf '%s [y/N] ' "$1"
    read -r answer
    [ "$answer" = y ]
}

case "$2" in
key)
    # The management key is random and kept on the YubiKey behind the PIN, so the PIN and PUK are all there is to keep
    ykman piv access change-pin --pin 123456
    ykman piv access change-puk --puk 12345678
    ykman piv access change-management-key --generate --protect --algorithm AES256 \
        --management-key 010203040506070801020304050607080102030405060708
    ykman piv keys generate --algorithm ECCP384 --pin-policy ALWAYS --touch-policy ALWAYS 9c "root-$ROOT.pub"
    # Yubico's word that the key was made on it and can't leave. It names the YubiKey's serial, so it isn't published
    ykman piv keys attest 9c "root-$ROOT.attestation.crt"
    ykman piv certificates export f9 "root-$ROOT.attestation-ca.crt"
    ;;
root)
    [ ! -e "root-$ROOT.crt" ] || { echo "root-$ROOT.crt exists" >&2; exit 1; }
    openssl req -x509 -new -key "$KEY" -sha384 -subj "/C=AU/O=Titmuss Homelab/CN=$NAME $upper" -not_after "$END" \
        -extensions root -out "root-$ROOT.crt"
    : > "root-$ROOT.index"
    echo 01 > "root-$ROOT.crlnumber"
    openssl x509 -in "root-$ROOT.crt" -noout -text -fingerprint -sha256
    ;;
sign)
    openssl req -in "$3.csr" -noout -verify -subject
    echo "its key: $(openssl req -in "$3.csr" -noout -pubkey | openssl pkey -pubin -outform DER | sha256sum | cut -d' ' -f1)"
    confirm "Is that what the CA shows?"
    openssl x509 -req -in "$3.csr" -CA "root-$ROOT.crt" -CAkey "$KEY" -sha384 -days "$DAYS" \
        -extfile openssl.cnf -extensions "${3%%-*}" -out "$3.root-$ROOT.crt"
    openssl x509 -in "$3.root-$ROOT.crt" -noout -text
    openssl verify -x509_strict -CAfile "root-$ROOT.crt" "$3.root-$ROOT.crt"
    ;;
revoke)
    openssl x509 -in "$3" -noout -subject -serial -dates
    confirm "Revoke it?"
    openssl ca -cert "root-$ROOT.crt" -keyfile "$KEY" -revoke "$3" -crl_reason "${REASON:-keyCompromise}"
    ;;
crl)
    openssl ca -gencrl -cert "root-$ROOT.crt" -keyfile "$KEY" -crldays "$DAYS" -out "root-$ROOT.crl"
    rm -f ./*.old
    openssl crl -in "root-$ROOT.crl" -noout -text -CAfile "root-$ROOT.crt" -verify
    ;;
*)
    sed -n '2,7p' "$0"
    exit 1
    ;;
esac
