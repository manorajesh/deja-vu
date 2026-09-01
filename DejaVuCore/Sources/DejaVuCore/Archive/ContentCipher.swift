import CryptoKit
import Foundation

/// Per-clip and per-blob content encryption.
///
/// This is the layer that makes deletion mean something. The database as a whole is
/// encrypted by SQLCipher, but that key lives as long as the app does; a clip's payload is
/// additionally sealed under a key that exists only in that clip's row. Destroying the row
/// destroys the key, and every copy of the ciphertext — in freed pages, in the WAL, in a
/// backup taken last month — becomes permanently undecryptable. See `SecureDelete`.
public enum ContentCipher {
  /// AES-GCM, 96-bit random nonce, combined representation (nonce ‖ ciphertext ‖ tag).
  public static func seal(_ plaintext: Data, with key: Data) throws -> Data {
    let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key))
    guard let combined = box.combined else {
      throw ContentCipherError.sealFailed
    }
    return combined
  }

  public static func open(_ ciphertext: Data, with key: Data) throws -> Data {
    let box = try AES.GCM.SealedBox(combined: ciphertext)
    return try AES.GCM.open(box, using: SymmetricKey(data: key))
  }

  /// SHA-256 of the plaintext. Used both for clip-level dedupe and as the blob store's
  /// content address.
  public static func digest(_ data: Data) -> Data {
    Data(SHA256.hash(data: data))
  }
}

public enum ContentCipherError: Error, CustomStringConvertible {
  case sealFailed
  /// The clip's key column was already destroyed — the content is unrecoverable by design.
  case keyDestroyed

  public var description: String {
    switch self {
    case .sealFailed: return "AES-GCM sealing produced no combined representation"
    case .keyDestroyed: return "content key has been destroyed; the content is unrecoverable"
    }
  }
}
