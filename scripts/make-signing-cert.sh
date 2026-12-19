#!/bin/zsh
# Creates "Pulse Local Code Signing", a self-signed code-signing certificate in the login keychain (this Mac
# only). Builds signed with it keep one identity, so macOS remembers privacy answers (e.g. access to the
# Documents folder) across rebuilds; ad-hoc builds are a new app to it each time. Safe to run again.
# Remove it with Keychain Access (login ▸ My Certificates) if you no longer need it.
set -euo pipefail

NAME="Pulse Local Code Signing"
if security find-certificate -c "$NAME" >/dev/null 2>&1; then
    echo "already there: $NAME"
    exit 0
fi
OPENSSL=/opt/homebrew/bin/openssl
[[ -x $OPENSSL ]] || OPENSSL=/usr/bin/openssl
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

$OPENSSL req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes -subj "/CN=$NAME" \
    -addext "basicConstraints=critical,CA:false" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
# PKCS#12 with algorithms the macOS keychain imports
$OPENSSL pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" -out "$TMP/id.p12" -passout pass:pulse \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1
security import "$TMP/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P pulse -T /usr/bin/codesign
echo "created: $NAME"
