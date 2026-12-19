#!/bin/sh
# Refreshes LocalPackages/KPostQuantum/Sources/CKPQBoringSSL from a swift-crypto checkout's vendored
# BoringSSL, renaming CCryptoBoringSSL to CKPQBoringSSL everywhere (file names too).
# Usage: scripts/update_kpq_boringssl.sh <path to swift-crypto checkout>
# Then: cd LocalPackages/KPostQuantum && swift test (it checks K's copy against CryptoKit), update the
# commit in Package.swift's comment, and run QuantumSafeSelfTest in the app.
set -e
SRC="$1/Sources/CCryptoBoringSSL"
[ -d "$SRC" ] || { echo "no $SRC"; exit 1; }
DST="$(cd "$(dirname "$0")/.." && pwd)/LocalPackages/KPostQuantum/Sources/CKPQBoringSSL"
rm -rf "$DST"
cp -R "$SRC" "$DST"
cd "$DST"
rm -f CMakeLists.txt
find . -depth -name '*CCryptoBoringSSL*' | while read -r f; do
  mv "$f" "$(dirname "$f")/$(basename "$f" | sed 's/CCryptoBoringSSL/CKPQBoringSSL/g')"
done
grep -rl CCryptoBoringSSL . | while read -r f; do LC_ALL=C sed -i '' 's/CCryptoBoringSSL/CKPQBoringSSL/g' "$f"; done
if grep -rl CCryptoBoringSSL . >/dev/null; then echo "rename incomplete"; exit 1; fi
cat hash.txt
