// Signs update archives with the key the app checks them against (Ed25519).
//
//   swift Tools/sign-update.swift generate            new private key, base64
//   ... | swift Tools/sign-update.swift public        public half of the key on stdin
//   ... | swift Tools/sign-update.swift sign <file>   signature of <file>, base64
//
// The private key is only ever read from stdin, so it never shows up in the
// process list or on disk. Tools/make-dmg.sh feeds it from the login keychain.
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func keyFromInput() -> Curve25519.Signing.PrivateKey {
    guard let line = readLine(), let raw = Data(base64Encoded: line),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    else { fail("No usable private key on stdin") }
    return key
}

let arguments = CommandLine.arguments.dropFirst()
switch arguments.first {
case "generate":
    print(Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString())
case "public":
    print(keyFromInput().publicKey.rawRepresentation.base64EncodedString())
case "sign":
    guard let path = arguments.dropFirst().first,
          let data = FileManager.default.contents(atPath: path) else { fail("Nothing to sign") }
    guard let signature = try? keyFromInput().signature(for: data) else { fail("Signing failed") }
    print(signature.base64EncodedString())
default:
    fail("Usage: sign-update.swift generate | public | sign <file>")
}
