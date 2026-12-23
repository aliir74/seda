#!/bin/bash
# Keep the designated requirement stable across rebuilds. An ad hoc signature
# pins the executable hash, so even a patch can invalidate macOS privacy grants.
set -euo pipefail
app=${1:?Expected the path to Seda.app}
identity=${CODESIGN_IDENTITY:-}
if [[ "$identity" == "-" ]]; then
    echo "Seda needs a reusable signing identity. Unset CODESIGN_IDENTITY for local signing." >&2
    exit 1
fi

if [[ -n "$identity" ]]; then
    codesign --force --sign "$identity" "$app"
else
    # A private, per-builder fallback for people without an Apple certificate.
    # Never install a trust root or add a signing key to the login keychain.
    umask 077
    dir="${SEDA_SIGNING_DIR:-$HOME/Library/Application Support/Seda Signing}"
    tmp=$(mktemp -d)
    kc="$tmp/build.keychain-db"
    cleanup() {
        if [[ -f "$kc" ]]; then security delete-keychain "$kc"; fi
        rm -f "$tmp/sign.p12"
        rmdir "$tmp"
    }
    trap cleanup EXIT
    if [[ ! -d "$dir" ]]; then
        mkdir -p "$(dirname "$dir")"
        mkdir -m 700 "$dir"
        /usr/bin/openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
            -subj '/CN=Seda Local Signing' -addext 'basicConstraints=critical,CA:FALSE' \
            -addext 'keyUsage=critical,digitalSignature' -addext 'extendedKeyUsage=critical,codeSigning' \
            -keyout "$dir/key.pem" -out "$dir/cert.pem"
    fi
    if [[ ! -s "$dir/key.pem" || ! -s "$dir/cert.pem" || -L "$dir" || -L "$dir/key.pem" ||
          "$(stat -f '%u:%Lp' "$dir")" != "$(id -u):700" || "$(stat -f '%u:%Lp' "$dir/key.pem")" != "$(id -u):600" ]]; then
        echo "Restore the original private signing directory at $dir (directory 700, key 600)." >&2
        exit 1
    fi
    /usr/bin/openssl x509 -in "$dir/cert.pem" -checkend 0 -noout
    password=$(/usr/bin/openssl rand -hex 32)
    /usr/bin/openssl pkcs12 -export -inkey "$dir/key.pem" -in "$dir/cert.pem" \
        -out "$tmp/sign.p12" -passout "pass:$password"
    security create-keychain -p "$password" "$kc"
    security unlock-keychain -p "$password" "$kc"
    security import "$tmp/sign.p12" -k "$kc" -P "$password" -T /usr/bin/codesign
    security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$kc" >/dev/null
    codesign --force --keychain "$kc" --sign 'Seda Local Signing' "$app"
fi
codesign --verify --strict "$app"
requirement=$(codesign -d -r- "$app" 2>&1)
if [[ "$requirement" != *"designated => "* || "$requirement" == *cdhash* ]]; then
    echo "Seda's signature does not provide a stable designated requirement." >&2
    exit 1
fi
