#!/usr/bin/env bash
# L5 (library availability for Dart FFI) and L6 (EK cert + transient AK certify). Read-only / transient; no persistent handles, no clear.
set -u
W="$(mktemp -d)"; trap 'tpm2_flushcontext -t 2>/dev/null; rm -rf "$W"; echo "cleaned=yes"' EXIT
echo "### L5"
ldconfig -p | grep -E "libtss2-(esys|tcti-device|tctildr|rc|mu)" | sed 's/^ *//' | head
echo "dart: $(command -v dart || echo absent)  python3: $(command -v python3 || echo absent)"
python3 - <<'PY' 2>&1
import ctypes
lib = ctypes.CDLL("libtss2-esys.so.0"); tcti = ctypes.CDLL("libtss2-tcti-device.so.0")
print("L5.esys_load=ok tcti_load=ok")
PY
echo "### L6"
echo "ek_cert_nv: $(tpm2_getcap handles-nv-index 2>&1 | tr '\n' ' ' | cut -c1-200)"
tpm2_nvread 0x01c00002 -C o -o "$W/ek.crt" 2>&1 | head -2
[ -s "$W/ek.crt" ] && { echo "L6.ek_cert_bytes=$(wc -c < "$W/ek.crt")"; openssl x509 -inform DER -in "$W/ek.crt" -noout -subject -issuer 2>&1 | head -2; } || echo "L6.ek_cert=absent"
tpm2_createek -c "$W/ek.ctx" -G ecc -Q 2>&1 | head -2
tpm2_createak -C "$W/ek.ctx" -c "$W/ak.ctx" -G ecc -g sha256 -s ecdsa -u "$W/ak.pub" -n "$W/ak.name" -Q 2>&1 | head -2
tpm2_createprimary -C n -c "$W/p.ctx" -Q && tpm2_create -C "$W/p.ctx" -G ecc256:ecdsa-sha256 -u "$W/t.pub" -r "$W/t.priv" -Q && tpm2_load -C "$W/p.ctx" -u "$W/t.pub" -r "$W/t.priv" -c "$W/t.ctx" -Q
tpm2_certify -C "$W/ak.ctx" -c "$W/t.ctx" -g sha256 -o "$W/att" -s "$W/attsig" -f plain -Q 2>&1 | head -2
[ -s "$W/attsig" ] && echo "L6.certify_sig_bytes=$(wc -c < "$W/attsig") attest_bytes=$(wc -c < "$W/att")" || echo "L6.certify=failed"
tpm2_readpublic -c "$W/ak.ctx" -f pem -o "$W/ak.pem" -Q && openssl dgst -sha256 -verify "$W/ak.pem" -signature "$W/attsig" "$W/att" 2>&1 | head -1
