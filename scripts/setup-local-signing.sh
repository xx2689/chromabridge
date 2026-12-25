#!/bin/zsh
# Create a persistent local self-signed Code Signing certificate in the user's login keychain.
# Once created, macos/build.sh automatically signs ChromaBridge.app with this identity so
# local rebuilds preserve macOS Screen Recording (TCC) permissions across updates.
set -euo pipefail

CERT_NAME="${CHROMABRIDGE_LOCAL_CERT_NAME:-ChromaBridge Local Signer}"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "${KEYCHAIN}" 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
  echo "[signing] Persistent local certificate already exists and is trusted: ${CERT_NAME}"
  exit 0
fi

TMPDIR_CERT="$(mktemp -d)"
trap 'rm -rf "${TMPDIR_CERT}"' EXIT

cat > "${TMPDIR_CERT}/cert.cfg" <<EOF
[req]
distinguished_name = req_dn
x509_extensions = v3_codesign
prompt = no

[req_dn]
CN = ${CERT_NAME}
O = ChromaBridge Local Development

[v3_codesign]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

echo "[1/3] Generating 10-year self-signed Code Signing certificate (${CERT_NAME})..."
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "${TMPDIR_CERT}/key.pem" \
  -out "${TMPDIR_CERT}/cert.pem" \
  -days 3650 \
  -config "${TMPDIR_CERT}/cert.cfg" \
  2>/dev/null

# Legacy PKCS12 algorithms are required for compatibility with macOS `security import`
P12_PASS="chromabridge-local-import"
if openssl pkcs12 -help 2>&1 | grep -q -- "-legacy"; then
  openssl pkcs12 -export -legacy \
    -inkey "${TMPDIR_CERT}/key.pem" \
    -in "${TMPDIR_CERT}/cert.pem" \
    -out "${TMPDIR_CERT}/cert.p12" \
    -passout "pass:${P12_PASS}"
else
  openssl pkcs12 -export \
    -inkey "${TMPDIR_CERT}/key.pem" \
    -in "${TMPDIR_CERT}/cert.pem" \
    -out "${TMPDIR_CERT}/cert.p12" \
    -passout "pass:${P12_PASS}"
fi

echo "[2/3] Importing private key and certificate into login keychain..."
security import "${TMPDIR_CERT}/cert.p12" \
  -k "${KEYCHAIN}" \
  -P "${P12_PASS}" \
  -T /usr/bin/codesign \
  -T /usr/bin/security >/dev/null

echo "[3/3] Setting Code Signing trust in login keychain (macOS may prompt for your password/Touch ID once)..."
security add-trusted-cert -r trustRoot -p codeSign -k "${KEYCHAIN}" "${TMPDIR_CERT}/cert.pem"

echo ""
echo "Verified code-signing identities:"
security find-identity -v -p codesigning "${KEYCHAIN}" | grep -F "${CERT_NAME}" || true
