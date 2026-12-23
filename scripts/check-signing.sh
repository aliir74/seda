#!/bin/bash
# Sign two distinct builds with an isolated test identity. Each build must
# satisfy the first one's designated requirement without sharing a code hash.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export SEDA_SIGNING_DIR="$tmp/identity"
unset CODESIGN_IDENTITY
app="$tmp/Seda.app"
ditto .build/Seda.app "$app"
# Exercise the first-build path separately from reuse. A different common name
# must still work when the certificate and key are paired in the signing folder.
mkdir -m 700 "$tmp/alternate"
(
    umask 077
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 1 \
        -subj '/CN=Seda CI Fixture' -addext 'basicConstraints=critical,CA:FALSE' \
        -addext 'keyUsage=critical,digitalSignature' -addext 'extendedKeyUsage=critical,codeSigning' \
        -keyout "$tmp/alternate/key.pem" -out "$tmp/alternate/cert.pem"
)
SEDA_SIGNING_DIR="$tmp/alternate" ./scripts/sign-app.sh "$app"
./scripts/sign-app.sh "$app"
test "$(stat -f '%Lp' "$app/Contents/_CodeSignature/CodeResources")" = 644 || {
    echo "The signature must be readable by all users of the installed app." >&2
    exit 1
}
test "$(stat -f '%Lp' "$SEDA_SIGNING_DIR/key.pem")" = 600
first=$(codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p')
hash() { codesign -dv --verbose=4 "$app" 2>&1 | sed -n 's/^CDHash=//p'; }
original=$(hash)
test -n "$original" && test -n "$first" || exit 1
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 99999' "$app/Contents/Info.plist"
./scripts/sign-app.sh "$app"
test "$original" != "$(hash)"
codesign --verify --strict -R="$first" "$app"
codesign --force --sign - "$app"
if codesign --verify -R="$first" "$app" 2>/dev/null; then
    echo "An ad hoc build unexpectedly matched the previous identity." >&2
    exit 1
fi
echo "Updated bundle retained its signing identity. Ad hoc replacement rejected."
