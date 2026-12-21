#!/usr/bin/env bash
# Emits a TPM P-256 signature (DER hex) + uncompressed pubkey for offline verification, and the L1 reload arm.
# Transient objects, null hierarchy, empty auth. Run: ssh <host> 'bash -s' < ext_sig.sh
set -u
W="$(mktemp -d)"; trap 'tpm2_flushcontext -t 2>/dev/null; rm -rf "$W"; echo "cleaned=yes"' EXIT
tpm2_createprimary -C n -c "$W/p.ctx" -Q || exit 0
tpm2_create -C "$W/p.ctx" -G ecc256:ecdsa-sha256 -u "$W/e.pub" -r "$W/e.priv" -Q
tpm2_load -C "$W/p.ctx" -u "$W/e.pub" -r "$W/e.priv" -c "$W/e.ctx" -Q
printf 'atprobe-challenge' > "$W/m"
tpm2_sign -c "$W/e.ctx" -g sha256 -s ecdsa -o "$W/sig" -f plain "$W/m" -Q
tpm2_readpublic -c "$W/e.ctx" -f pem -o "$W/e.pem" -Q
echo "EXT_PUB=$(openssl ec -pubin -in "$W/e.pem" -conv_form uncompressed -outform DER 2>/dev/null | tail -c 65 | od -An -tx1 | tr -d ' \n')"
echo "EXT_MSG=atprobe-challenge"
echo "EXT_SIG=$(od -An -tx1 "$W/sig" | tr -d ' \n')"
tpm2_flushcontext -t 2>/dev/null
echo "### L1 reload arm: blob persisted to disk, reloaded under a fresh primary + fresh process"
tpm2_create -C "$W/p.ctx" -G hmac -u "$W/h.pub" -r "$W/h.priv" -Q
printf 'atprobe-salt' > "$W/s"
tpm2_load -C "$W/p.ctx" -u "$W/h.pub" -r "$W/h.priv" -c "$W/h1.ctx" -Q
a=$(tpm2_hmac -c "$W/h1.ctx" "$W/s" | od -An -tx1 | tr -d ' \n')
tpm2_flushcontext -t 2>/dev/null; tpm2_flushcontext -l 2>/dev/null
tpm2_createprimary -C n -c "$W/p2.ctx" -Q
tpm2_load -C "$W/p2.ctx" -u "$W/h.pub" -r "$W/h.priv" -c "$W/h2.ctx" -Q && b=$(tpm2_hmac -c "$W/h2.ctx" "$W/s" | od -An -tx1 | tr -d ' \n') || b=LOAD_FAILED
echo "L1.reload_same_primary_template_equal=$([ "$a" = "$b" ] && echo yes || echo "NO($b)")"
