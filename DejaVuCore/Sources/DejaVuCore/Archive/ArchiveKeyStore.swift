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
  ///
  /// `wasCreated` matters more than it looks: minting a key when one already existed but
  /// could not be read turns an existing archive into undecryptable noise. Callers must
  /// check it against whether a database is already on disk.
  func loadOrCreateKey(named name: String) throws -> (key: Data, wasCreated: Bool) {
    if let existing = try key(named: name) {
      return (existing, false)
    }
    let fresh = Data.randomKey()
    try store(fresh, named: name)
    return (fresh, true)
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

/// The real key store: a generic-password item in the keychain.
///
/// Prefers the data-protection keychain, which is what binds an item to this application's
/// code signing identity — a different binary, or a re-signed one, cannot read it. Paired
/// with `WhenUnlockedThisDeviceOnly` so the key is never in an iCloud Keychain sync set and
/// never leaves the machine in a backup.
///
/// The data-protection keychain requires the `keychain-access-groups` entitlement, which
/// only a provisioned signing identity can carry. A locally-built or ad-hoc-signed copy has
/// no such identity and every call returns `errSecMissingEntitlement`, so this falls back to
/// the legacy file keychain rather than refusing to launch. The fallback is a genuine
/// weakening — the legacy keychain scopes access by ACL rather than by code signature — and
/// it is reported, not hidden.
public struct KeychainKeyStore: ArchiveKeyStore {
  private let service: String

  public init(service: String = "com.mano.dejavu.archive") {
    self.service = service
  }

  /// Whether the last operation had to fall back. Surfaced so the app can say so.
  public static let usedLegacyKeychain = Mutex(false)

  private func baseQuery(_ name: String, dataProtection: Bool) -> [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: name
    ]
    if dataProtection {
      query[kSecUseDataProtectionKeychain as String] = true
    }
    return query
  }

  /// Runs `attempt` against the data-protection keychain, retrying on the legacy one only
  /// when the entitlement is missing. Any other failure is a real failure and propagates.
  private func withKeychain(_ attempt: (Bool) -> OSStatus) -> OSStatus {
    let status = attempt(true)
    guard status == errSecMissingEntitlement else { return status }
    Self.usedLegacyKeychain.set(true)
    return attempt(false)
  }

  /// Looks in the data-protection keychain first, then the legacy one.
  ///
  /// Both must be searched, and this is the subtle part: querying the data-protection
  /// keychain without the entitlement returns `errSecItemNotFound`, not a permission error.
  /// A read that stopped there would conclude "no key exists", mint a fresh one, and leave
  /// the existing archive permanently undecryptable — on every single launch.
  public func key(named name: String) throws -> Data? {
    for dataProtection in [true, false] {
      var item: CFTypeRef?
      var query = baseQuery(name, dataProtection: dataProtection)
      query[kSecReturnData as String] = true
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      let status = SecItemCopyMatching(query as CFDictionary, &item)

      switch status {
      case errSecSuccess:
        if !dataProtection { Self.usedLegacyKeychain.set(true) }
        return item as? Data
      case errSecItemNotFound, errSecMissingEntitlement:
        continue
      default:
        throw KeyStoreError.keychain(status, "read")
      }
    }
    return nil
  }

  public func store(_ key: Data, named name: String) throws {
    let status = withKeychain { dataProtection in
      var attributes = baseQuery(name, dataProtection: dataProtection)
      attributes[kSecValueData as String] = key
      attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      return SecItemAdd(attributes as CFDictionary, nil)
    }
    if status == errSecDuplicateItem {
      let updateStatus = withKeychain { dataProtection in
        SecItemUpdate(
          baseQuery(name, dataProtection: dataProtection) as CFDictionary,
          [kSecValueData as String: key] as CFDictionary
        )
      }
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
    let status = withKeychain { dataProtection in
      SecItemDelete(baseQuery(name, dataProtection: dataProtection) as CFDictionary)
    }
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw KeyStoreError.keychain(status, "delete")
    }
  }
}

/// A minimal lock-guarded box, so the fallback flag is readable from anywhere.
public final class Mutex<Value>: @unchecked Sendable {
  private var value: Value
  private let lock = NSLock()

  public init(_ value: Value) { self.value = value }

  public func get() -> Value {
    lock.lock(); defer { lock.unlock() }
    return value
  }

  public func set(_ newValue: Value) {
    lock.lock(); defer { lock.unlock() }
    value = newValue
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
