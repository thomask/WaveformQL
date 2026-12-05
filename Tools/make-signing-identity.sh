#!/bin/zsh
# One-time: creates the self-signed "WaveformQL" code-signing certificate that `./build.sh --release` signs with, so
# releases carry no personal name. Saved as ~/.config/waveformql/signing.p12 (or $WAVEFORMQL_P12). Keep that file:
# with a new certificate macOS sees the next release as a different app, and users re-grant its permissions.
set -euo pipefail
OUT=${WAVEFORMQL_P12:-$HOME/.config/waveformql/signing.p12}
[[ -e $OUT ]] && { echo "$OUT already exists"; exit 1; }
mkdir -p ${OUT:h}
TMP=$(mktemp -d)
trap 'rm -f $TMP/*.pem $TMP/cert.cnf; rmdir $TMP' EXIT

cat > $TMP/cert.cnf <<'CNF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = WaveformQL
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF

# Apple's LibreSSL: its PKCS#12 encryption is one macOS's `security import` reads (OpenSSL 3's default isn't).
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config $TMP/cert.cnf \
  -keyout $TMP/key.pem -out $TMP/cert.pem 2>/dev/null
# The password only satisfies the format; the file's permissions are what protect it.
/usr/bin/openssl pkcs12 -export -inkey $TMP/key.pem -in $TMP/cert.pem -name WaveformQL \
  -passout pass:waveformql -out $OUT
chmod 600 $OUT
echo "Created $OUT"
