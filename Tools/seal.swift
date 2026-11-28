// Usage: swift Tools/seal.swift <passphrase> <base> <model> <key> <out>
// Must stay in step with Vault.derive in Sources/RawFlow/Vault.swift.
import Foundation
import CryptoKit

let a = CommandLine.arguments
guard a.count == 6 else { print("usage: seal <pass> <base> <model> <key> <out>"); exit(1) }
var h = Data("pixellab.vault.v1".utf8) + Data(a[1].utf8)
for _ in 0..<200_000 { h = Data(SHA256.hash(data: h)) }
let payload = try JSONSerialization.data(withJSONObject: ["key": a[4], "base": a[2], "model": a[3]])
let box = try AES.GCM.seal(payload, using: SymmetricKey(data: h))
try box.combined!.write(to: URL(fileURLWithPath: a[5]))
print("sealed \(box.combined!.count) bytes")
