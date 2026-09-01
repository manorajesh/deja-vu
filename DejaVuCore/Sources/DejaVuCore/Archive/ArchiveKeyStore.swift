import Foundation
import Security

/// Where the database keys live.
///
/// A protocol rather than a concrete Keychain call so that tests — which run from an
/// unsigned binary with no usable Keychain — can exercise every path that touches a key.
public protocol ArchiveKeyStore: Sendable {
  func key(named name: String) throws -> Data?
  func store(_ key: Data, named name: String) throws
  func deleteKey(named name: String) throws
}

public extension ArchiveKeyStore {
  /// Returns the existing key, or mints and stores a fresh 32-byte one.
  func loadOrCreateKey(named name: String) throws -> Data {
    if let existing = try key(named: name) {
      return existing
    }
    let fresh = Data.randomKey()
    try store(fresh, named: name)
    return fresh
  }
}

public enum KeyStoreError: Error, CustomStringConvertible {
  case keychain(OSStatus, String)
  case randomGenerationFailed(Int32)

  public var description: String {
    switch self {
    case .keychain(let status, let operation):
      let message = SecCopyErrorMessageString(status, nil) as String? ?? "unknown"
      return "Keychain \(operation) failed with status \(status): \(message)"
    case .randomGenerationFailed(let status):
      return "SecRandomCopyBytes failed with status \(status)"
    }
  }
}

public extension Data {
  /// A 256-bit key straight from the system CSPRNG.
  static func randomKey(byteCount: Int = 32) -> Data {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
    precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
    return Data(bytes)
  }
}

/// The real key store: a generic-password item in the data-protection keychain.
///
/// `kSecUseDataProtectionKeychain` is what binds the item to this application's code
/// signing identity — a different binary, or a re-signed one, cannot read it. Paired with
/// `WhenUnlockedThisDeviceOnly` so the key is never in an iCloud Keychain sync set and
/// never leaves the machine in a backup.
public struct KeychainKeyStore: ArchiveKeyStore {
  private let service: String

  public init(service: String = "com.mano.dejavu.archive") {
    self.service = service
  }

  private func baseQuery(_ name: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: name,
      kSecUseDataProtectionKeychain as String: true
    ]
  }

  public func key(named name: String) throws -> Data? {
    var query = baseQuery(name)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne

    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    switch status {
    case errSecSuccess:
      return item as? Data
    case errSecItemNotFound:
      return nil
    default:
      throw KeyStoreError.keychain(status, "read")
    }
  }

  public func store(_ key: Data, named name: String) throws {
    var attributes = baseQuery(name)
    attributes[kSecValueData as String] = key
    attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

    let status = SecItemAdd(attributes as CFDictionary, nil)
    if status == errSecDuplicateItem {
      let update = [kSecValueData as String: key] as CFDictionary
      let updateStatus = SecItemUpdate(baseQuery(name) as CFDictionary, update)
      guard updateStatus == errSecSuccess else {
        throw KeyStoreError.keychain(updateStatus, "update")
      }
      return
    }
    guard status == errSecSuccess else {
      throw KeyStoreError.keychain(status, "add")
    }
  }

  public func deleteKey(named name: String) throws {
    let status = SecItemDelete(baseQuery(name) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw KeyStoreError.keychain(status, "delete")
    }
  }
}

/// For tests and for the plaintext export path, which is deliberately keyless.
public final class InMemoryKeyStore: ArchiveKeyStore, @unchecked Sendable {
  private var keys: [String: Data] = [:]
  private let lock = NSLock()

  public init() {}

  public func key(named name: String) throws -> Data? {
    lock.lock(); defer { lock.unlock() }
    return keys[name]
  }

  public func store(_ key: Data, named name: String) throws {
    lock.lock(); defer { lock.unlock() }
    keys[name] = key
  }

  public func deleteKey(named name: String) throws {
    lock.lock(); defer { lock.unlock() }
    keys[name] = nil
  }
}
