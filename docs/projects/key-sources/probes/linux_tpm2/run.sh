#!/usr/bin/env bash
# L0/L1/L2/L3 on Linux with tpm2-tools. Transient objects only, null hierarchy, empty auth;
# no clear/evictcontrol/nvdefine/PCR change. Run: ssh <host> 'bash -s' < run.sh
set -u
W="$(mktemp -d)"; trap 'rm -rf "$W"; echo "cleaned=yes"' EXIT
echo "env: $(uname -a) | $(. /etc/os-release; echo "$PRETTY_NAME") | $(systemctl --version | head -1) | tpm2-tools $(tpm2_getcap -v 2>&1 | head -1)"
echo "### L0"; ls -l /dev/tpm* 2>&1; cat /sys/class/tpm/tpm0/tpm_version_major 2>&1
tpm2_getcap properties-fixed 2>&1 | grep -A2 -E "TPM2_PT_MANUFACTURER|FIRMWARE_VERSION" || true
tpm2_getcap properties-variable 2>&1 | grep -A1 -E "ownerAuthSet|lockoutCounter" || true
tpm2_getcap handles-persistent 2>&1 | head
echo "### L3"; tpm2_getcap algorithms 2>&1 | grep -E "^(ecc|ecdsa|ecdh|hmac|eddsa|keyedhash):" ; tpm2_getcap commands 2>&1 | grep -E "TPM2_CC_(HMAC|EncryptDecrypt|ECDH_ZGen)" || echo "no HMAC/EncryptDecrypt/ECDH_ZGen cc lines"
echo "### L1 HMAC determinism"
tpm2_createprimary -C n -c "$W/p.ctx" -Q 2>&1 || exit 0
tpm2_create -C "$W/p.ctx" -G hmac -u "$W/h.pub" -r "$W/h.priv" -Q 2>&1
tpm2_load -C "$W/p.ctx" -u "$W/h.pub" -r "$W/h.priv" -c "$W/h.ctx" -Q
printf 'atprobe-salt' > "$W/s"; printf 'atprobe-salt2' > "$W/s2"
a=$(tpm2_hmac -c "$W/h.ctx" "$W/s" | sha256sum); b=$(tpm2_hmac -c "$W/h.ctx" "$W/s" | sha256sum); c=$(tpm2_hmac -c "$W/h.ctx" "$W/s2" | sha256sum)
echo "L1.sameSalt_equal=$([ "$a" = "$b" ] && echo yes || echo NO) L1.otherSalt_differs=$([ "$a" != "$c" ] && echo yes || echo NO)"
tpm2_flushcontext -t 2>/dev/null
echo "### L2 sign P-256 (r,s lengths; verify offline in Dart ApkamSignatureVerifier after compact-hex conversion)"
tpm2_create -C "$W/p.ctx" -G ecc256:ecdsa-sha256 -u "$W/e.pub" -r "$W/e.priv" -Q
tpm2_load -C "$W/p.ctx" -u "$W/e.pub" -r "$W/e.priv" -c "$W/e.ctx" -Q
printf 'atprobe-challenge' > "$W/m"
tpm2_sign -c "$W/e.ctx" -g sha256 -s ecdsa -o "$W/sig.tpmt" -f plain "$W/m" 2>&1 && echo "sig bytes: $(wc -c < "$W/sig.tpmt")"
tpm2_readpublic -c "$W/e.ctx" -f pem -o "$W/e.pem" -Q && openssl dgst -sha256 -verify "$W/e.pem" -signature "$W/sig.tpmt" "$W/m" 2>&1 | head -1
