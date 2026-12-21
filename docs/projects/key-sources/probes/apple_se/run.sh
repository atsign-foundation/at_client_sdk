#!/usr/bin/env bash
# Apple SE lane. Non-destructive: no keychain items are created (CryptoKit SE keys are transient;
# blobs live only in a mktemp dir removed at exit). Label prefix atprobe- reserved for any keychain arm.
set -u
D="$(cd "$(dirname "$0")" && pwd)"; W="$(mktemp -d "${TMPDIR:-/tmp}/atprobe-XXXXXX")"
trap 'rm -rf "$W"; echo "cleaned=yes"' EXIT
echo "env: $(sw_vers -productVersion) build=$(sw_vers -buildVersion) arch=$(uname -m) chip=$(sysctl -n machdep.cpu.brand_string 2>/dev/null) swift=$(swiftc --version 2>&1 | head -1)"
MC="$W/mc"; mkdir -p "$MC"
swiftc -module-cache-path "$MC" -o "$W/se_probe" "$D/se_probe.swift" 2>&1 | tail -5 || true
echo "### compile ML probe (A2/A3)"
swiftc -module-cache-path "$MC" -o "$W/mlprobe" "$D/mlprobe.swift" 2>&1 | grep -E "error" | head -5 || true
P="$W/se_probe"; [ -x "$P" ] || { echo "BUILD_FAILED se_probe"; exit 0; }
echo "### env";  "$P" env
echo "### A1";   "$P" a1
echo "### A4 (3 processes, same key)"
"$P" a4gen "$W/k.blob" "$W/peer.pub"; "$P" a4use "$W/k.blob" "$W/peer.pub"; "$P" a4use "$W/k.blob" "$W/peer.pub"; "$P" a4other "$W/peer.pub"
echo "### A5 arm1 (dataRepresentation reload, fresh process)"
"$P" a5save "$W/s.blob"; "$P" a5load "$W/s.blob"
echo "### A2/A3"
[ -x "$W/mlprobe" ] && "$W/mlprobe" || echo "ml: API absent or not compilable on this SDK"
