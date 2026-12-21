#!/bin/sh
# Prints the code signing identity that install.sh and bar/install.sh sign with, and
# creates one the first time, so that no one has to.
#
# macOS gives the Accessibility permission to a signature. An unsigned build is a new
# signature every time, so every build would need the permission again. Signed with the
# same identity, every build is the same program to macOS and keeps the permission.
#
# The identity is, in order: TATAMI_SIGN_IDENTITY, the name in
# ~/.config/tatami/sign-identity, or "tatami local signing", a self-signed certificate
# that this script makes in the login keychain. It is only good for signing code on this
# Mac. Exits non-zero, printing nothing, when there is no identity and none could be made:
# the installers then go on without signing.
set -eu

if [ -n "${TATAMI_SIGN_IDENTITY:-}" ]; then
    echo "$TATAMI_SIGN_IDENTITY"
    exit 0
fi

saved="$HOME/.config/tatami/sign-identity"
if [ -s "$saved" ]; then
    cat "$saved"
    exit 0
fi

name="tatami local signing"
remember() {
    mkdir -p "$(dirname "$saved")"
    echo "$name" >"$saved"
    echo "$name"
}

if security find-certificate -c "$name" >/dev/null 2>&1; then
    remember
    exit 0
fi

dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
cat >"$dir/certificate.cnf" <<CONF
[req]
distinguished_name = name
prompt = no
x509_extensions = signing
[name]
CN = $name
[signing]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONF
# /usr/bin/openssl is the system's LibreSSL, whose PKCS#12 files the keychain imports.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$dir/certificate.cnf" \
    -keyout "$dir/key.pem" -out "$dir/certificate.pem" >/dev/null 2>&1
/usr/bin/openssl pkcs12 -export -name "$name" -inkey "$dir/key.pem" \
    -in "$dir/certificate.pem" -passout pass:tatami -out "$dir/identity.p12" >/dev/null 2>&1
# -T lets codesign use the key without asking each time. Some macOS versions still ask
# once: choose Always Allow.
security import "$dir/identity.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
    -P tatami -T /usr/bin/codesign >/dev/null
echo "made a code signing identity, \"$name\", in the login keychain:" \
    "builds signed with it keep the Accessibility permission" >&2
remember
