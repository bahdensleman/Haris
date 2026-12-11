// 1.1.1 T6: verifies a Sparkle EdDSA (Ed25519) signature with CryptoKit, so no
// Sparkle tool or keychain is needed. Exit 0 when valid, 1 when not, 2 on bad input.
//   usage: swift scripts/verify-eddsa.swift <public key, base64> <signature, base64> <file>
import CryptoKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4,
      let key = Data(base64Encoded: arguments[1]),
      let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
      let signature = Data(base64Encoded: arguments[2]),
      let file = FileManager.default.contents(atPath: arguments[3]) else { exit(2) }
exit(publicKey.isValidSignature(signature, for: file) ? 0 : 1)
