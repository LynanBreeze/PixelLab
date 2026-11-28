import Foundation
import CryptoKit

/// The company API settings that ship inside the app, sealed with AES-GCM under
/// a key stretched from a passphrase. Without the passphrase the bundled file
/// is opaque; once entered, the passphrase is kept in `SecretStore`'s
/// machine-bound file so the app doesn't ask again.
enum Vault {
    struct Payload: Codable { let key: String; let base: String; let model: String }

    static var bundledURL: URL? { Bundle.main.url(forResource: "agent", withExtension: "sealed") }
    static var available: Bool { bundledURL != nil }

    static func derive(_ pass: String) -> SymmetricKey {
        var h = Data("pixellab.vault.v1".utf8) + Data(pass.utf8)
        for _ in 0..<200_000 { h = Data(SHA256.hash(data: h)) }
        return SymmetricKey(data: h)
    }

    static func open(passphrase: String) -> Payload? {
        guard let url = bundledURL, let d = try? Data(contentsOf: url),
              let box = try? AES.GCM.SealedBox(combined: d),
              let plain = try? AES.GCM.open(box, using: derive(passphrase)) else { return nil }
        return try? JSONDecoder().decode(Payload.self, from: plain)
    }

    /// Checks the passphrase and, if right, remembers it on this Mac.
    @discardableResult static func unlock(_ passphrase: String) -> Bool {
        let p = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard open(passphrase: p) != nil else { return false }
        SecretStore.setPassphrase(p)
        return true
    }

    static func unlocked() -> Payload? {
        guard let p = SecretStore.passphrase() else { return nil }
        return open(passphrase: p)
    }
}
