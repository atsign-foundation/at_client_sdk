// Apple SE probes A1 (sign), A4 (ECDH determinism), A5 arm1 (dataRepresentation reload), A2/A3 availability.
// Usage: se_probe <mode> ; modes: env | a1 | a4gen | a4use <blobfile> <peerfile> | a5save <blobfile> | a5load <blobfile>
// Never prints secrets; blobs go to $TMPDIR files only, removed by run.sh.
import Foundation
import CryptoKit

func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
func out(_ k: String, _ v: Any) { print("\(k)=\(v)") }
let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "env"

func fail(_ id: String, _ e: Error) -> Never { out(id, "ERROR \(e)"); exit(2) }

switch mode {
case "env":
  out("secureEnclaveAvailable", SecureEnclave.isAvailable)
case "a1":
  do {
    let key = try SecureEnclave.P256.Signing.PrivateKey()
    let msg = Data("atprobe-pkam-challenge".utf8)
    let sig = try key.signature(for: msg)            // CryptoKit hashes internally: pass data, not digest
    let pk = key.publicKey
    out("a1.x963Len", pk.x963Representation.count)
    out("a1.rawLen", pk.rawRepresentation.count)
    out("a1.sigRawLen", sig.rawRepresentation.count)
    out("a1.verifyOK", pk.isValidSignature(sig, for: msg))
    out("a1.verifyTamperedMsg", pk.isValidSignature(sig, for: Data("atprobe-pkam-challengX".utf8)))
    // compact hex (r||s ASCII hex, 128 chars) conversion; pubkey 04||X||Y hex
    out("a1.compactHexLen", hex(sig.rawRepresentation).count)
    out("a1.pubHexLen", hex(pk.x963Representation).count)
    out("a1.pubHexPrefix04", hex(pk.x963Representation).hasPrefix("04"))
    // cross-check vs independent software verifier built from x963 bytes
    let sw = try P256.Signing.PublicKey(x963Representation: pk.x963Representation)
    out("a1.swVerifyOK", sw.isValidSignature(sig, for: msg))
  } catch { fail("a1", error) }
case "a4gen":
  do {
    let k = try SecureEnclave.P256.KeyAgreement.PrivateKey()
    let peer = P256.KeyAgreement.PrivateKey()
    try k.dataRepresentation.write(to: URL(fileURLWithPath: args[2]))
    try peer.publicKey.x963Representation.write(to: URL(fileURLWithPath: args[3]))
    let z = try k.sharedSecretFromKeyAgreement(with: peer.publicKey)
    out("a4.zSha", z.withUnsafeBytes { hex(Data(SHA256.hash(data: $0))) })
  } catch { fail("a4gen", error) }
case "a4use":
  do {
    let k = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: try Data(contentsOf: URL(fileURLWithPath: args[2])))
    let peer = try P256.KeyAgreement.PublicKey(x963Representation: try Data(contentsOf: URL(fileURLWithPath: args[3])))
    let z = try k.sharedSecretFromKeyAgreement(with: peer)
    out("a4.zSha", z.withUnsafeBytes { hex(Data(SHA256.hash(data: $0))) })
  } catch { fail("a4use", error) }
case "a4other":
  do {
    let k = try SecureEnclave.P256.KeyAgreement.PrivateKey()
    let peer = try P256.KeyAgreement.PublicKey(x963Representation: try Data(contentsOf: URL(fileURLWithPath: args[2])))
    let z = try k.sharedSecretFromKeyAgreement(with: peer)
    out("a4.otherKeyZSha", z.withUnsafeBytes { hex(Data(SHA256.hash(data: $0))) })
  } catch { fail("a4other", error) }
case "a5save":
  do {
    let k = try SecureEnclave.P256.Signing.PrivateKey()
    try k.dataRepresentation.write(to: URL(fileURLWithPath: args[2]))
    try k.publicKey.x963Representation.write(to: URL(fileURLWithPath: args[2] + ".pub"))
    out("a5.saved", true)
  } catch { fail("a5save", error) }
case "a5load":
  do {
    let k = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: try Data(contentsOf: URL(fileURLWithPath: args[2])))
    let msg = Data("atprobe-reload".utf8)
    let sig = try k.signature(for: msg)
    let pub = try Data(contentsOf: URL(fileURLWithPath: args[2] + ".pub"))
    out("a5.reloadSignVerify", k.publicKey.isValidSignature(sig, for: msg))
    out("a5.samePub", k.publicKey.x963Representation == pub)
  } catch { fail("a5load", error) }
default: out("usage", "unknown mode")
}
