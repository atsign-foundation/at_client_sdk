// A2/A3 availability: compile-time probe. If these symbols do not exist in the installed SDK, compilation fails and run.sh records "API absent".
import CryptoKit
import Foundation
@available(macOS 26.0, *)
func probe() throws {
  let k = try SecureEnclave.MLDSA65.PrivateKey()
  let msg = Data("atprobe".utf8)
  let sig = try k.signature(for: msg)
  print("a2.pkLen=\(k.publicKey.rawRepresentation.count)")
  print("a2.sigLen=\(sig.count)")
  print("a2.verifyOK=\(k.publicKey.isValidSignature(sig, for: msg))")
  print("a2.verifyTampered=\(k.publicKey.isValidSignature(sig, for: Data("atprobeX".utf8)))")
  let kem = try SecureEnclave.MLKEM1024.PrivateKey()
  print("a3.pkLen=\(kem.publicKey.rawRepresentation.count)")
  let enc = try kem.publicKey.encapsulate()
  let ss = try kem.decapsulate(enc.encapsulated)
  print("a3.selfSecretEqual=\(ss == enc.sharedSecret)")
}
if #available(macOS 26.0, *) { do { try probe() } catch { print("a2a3.ERROR \(error)") } }
