#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="SkyHog Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "$CERT_NAME"; then
  echo "✓ Valid local code-signing identity '$CERT_NAME' already exists."
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/cert.cfg" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = dn
prompt             = no
x509_extensions    = codesign_ext

[ dn ]
CN = $CERT_NAME
O  = SkyHog Local

[ codesign_ext ]
keyUsage         = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
basicConstraints = critical,CA:FALSE
EOF

echo "▸ Generating 10-year self-signed code-signing certificate ($CERT_NAME)..."
# Use system /usr/bin/openssl (LibreSSL) or OpenSSL 3+ with -legacy so macOS security import always succeeds.
OPENSSL_BIN="/usr/bin/openssl"
if [[ ! -x "$OPENSSL_BIN" ]]; then
  OPENSSL_BIN="openssl"
fi

"$OPENSSL_BIN" req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/key.pem" \
  -out "$TMP_DIR/cert.pem" \
  -days 3650 \
  -config "$TMP_DIR/cert.cfg" 2>/dev/null

if "$OPENSSL_BIN" pkcs12 -help 2>&1 | grep -q -- "-legacy"; then
  "$OPENSSL_BIN" pkcs12 -export -legacy \
    -out "$TMP_DIR/identity.p12" \
    -inkey "$TMP_DIR/key.pem" \
    -in "$TMP_DIR/cert.pem" \
    -name "$CERT_NAME" \
    -passout pass:skyhog-local
else
  "$OPENSSL_BIN" pkcs12 -export \
    -out "$TMP_DIR/identity.p12" \
    -inkey "$TMP_DIR/key.pem" \
    -in "$TMP_DIR/cert.pem" \
    -name "$CERT_NAME" \
    -passout pass:skyhog-local
fi

echo "▸ Importing certificate & private key into login Keychain..."
security import "$TMP_DIR/identity.p12" \
  -k "$KEYCHAIN" \
  -P skyhog-local \
  -A \
  -T /usr/bin/codesign \
  -T /usr/bin/security

echo "▸ Trusting certificate for Code Signing (macOS may show a 1-time Touch ID / password prompt)..."
security add-trusted-cert -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem"

echo "▸ Verifying code-signing identity..."
security find-identity -v -p codesigning "$KEYCHAIN" | grep "$CERT_NAME"
echo "✓ Persistent code-signing identity '$CERT_NAME' is active! Rebuilds will NEVER reset macOS TCC permissions."
