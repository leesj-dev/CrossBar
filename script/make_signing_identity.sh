#!/usr/bin/env bash
# Creates the self-signed code signing identity that every CrossBar release is signed with, once, in the
# login keychain. CrossBar has no Apple Developer ID, so releases are not notarized; what this identity
# gives is a signature that stays the same from release to release, so macOS keeps CrossBar's Keychain
# items and permissions across updates. Keep a backup of the identity (Keychain Access → export the
# "CrossBar Self-Signed" certificate with its private key as .p12): a release signed with another one
# loses those grants.
#
# Usage: script/make_signing_identity.sh
set -euo pipefail

NAME="CrossBar Self-Signed"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if /usr/bin/security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
  echo "$NAME already exists in the login keychain"
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cat >"$WORK/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -sha256 \
  -config "$WORK/cert.cnf" -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null
# The .p12 only carries the key into the keychain; its password never leaves this script.
PASSWORD="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "$NAME" \
  -passout "pass:$PASSWORD" -out "$WORK/identity.p12"
/usr/bin/security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$PASSWORD" -T /usr/bin/codesign >/dev/null
echo "created $NAME in the login keychain"
