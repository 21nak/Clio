import CryptoKit
import Foundation
import Security

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

// The login Keychain stores only a device-bound Secure Enclave reference, never private scalar bytes.
let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "com.clio.app.update-signing",
    kSecAttrAccount as String: "Clio Update Signing",
    kSecAttrSynchronizable as String: false
]
let args = CommandLine.arguments
let pin = URL(fileURLWithPath: "scripts/update-public-key.txt")
var read = query
read[kSecReturnData as String] = true
var result: CFTypeRef?
let status = SecItemCopyMatching(read as CFDictionary, &result)
guard status == errSecSuccess, let reference = result as? Data else {
    fail("No accessible update key (\(status)); signing cannot provision or replace it")
}
let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: reference)
let bytes = key.publicKey.x963Representation
let encoded = bytes.base64EncodedString()
guard try String(contentsOf: pin, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == encoded else {
    fail("Local key does not match pinned public key")
}
print("Public key SHA-256: " + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
if args.count == 2, args[1] == "check" { exit(0) }
guard args.count == 3, args[1] == "sign", args[2].hasSuffix(".zip") else { fail("Expected check or sign <archive.zip>") }
let archive = URL(fileURLWithPath: args[2])
let data = try Data(contentsOf: archive)
let signature: Data
do {
    signature = try key.signature(for: data).derRepresentation
} catch {
    fail("Secure Enclave signing failed (\((error as NSError).code)). Unlock this Mac and retry with the same verified local ZIP.")
}
let verifier = try P256.Signing.PublicKey(x963Representation: bytes)
guard try verifier.isValidSignature(P256.Signing.ECDSASignature(derRepresentation: signature), for: data) else {
    fail("Signature verification failed")
}
try signature.write(to: archive.appendingPathExtension("sig"), options: .withoutOverwriting)
print("Verified detached signature for \(archive.lastPathComponent)")
