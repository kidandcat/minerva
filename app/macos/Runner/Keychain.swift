import FlutterMacOS
import Security

/// Minerva's own secrets (the vault key, the phone's pairing key) in the login Keychain
/// (lib/store/secrets.dart). The items are created by this app, so their access list trusts only
/// this app's signature: another program reading them (`security find-generic-password -w`, a
/// command the brain runs) makes macOS ask the user first.
///
/// Method channel `minerva/keychain`, items of the generic password class under the service
/// `com.kidandcat.minerva`, one account per name:
///   read {name}          -> String?   the value, nil when there is none
///   write {name, value}               creates or replaces the value
///   delete {name}                     removes it (nothing when there is none)
/// Keychain errors come back as FlutterError "keychain" with the OSStatus.
final class Keychain: NSObject {
  private static let service = "com.kidandcat.minerva"
  private let channel: FlutterMethodChannel
  // A Keychain call can wait on a prompt: never on the main thread.
  private let queue = DispatchQueue(label: "minerva.keychain")

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "minerva/keychain", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    guard let name = args["name"] as? String, !name.isEmpty else {
      result(FlutterError(code: "args", message: "name missing", details: nil))
      return
    }
    let value = args["value"] as? String
    queue.async {
      let answer: Any?
      switch call.method {
      case "read": answer = Keychain.read(name)
      case "write": answer = value == nil
        ? FlutterError(code: "args", message: "value missing", details: nil)
        : Keychain.write(name, value!)
      case "delete": answer = Keychain.delete(name)
      default: answer = FlutterMethodNotImplemented
      }
      DispatchQueue.main.async { result(answer) }
    }
  }

  private static func query(_ name: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: service,
     kSecAttrAccount as String: name]
  }

  private static func failure(_ status: OSStatus, _ what: String) -> FlutterError {
    let text = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
    return FlutterError(code: "keychain", message: "\(what): \(text)", details: Int(status))
  }

  private static func read(_ name: String) -> Any? {
    var q = query(name)
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = item as? Data else { return failure(status, "read \(name)") }
    return String(data: data, encoding: .utf8)
  }

  private static func write(_ name: String, _ value: String) -> Any? {
    let data = Data(value.utf8)
    let update = SecItemUpdate(query(name) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if update == errSecSuccess { return nil }
    if update != errSecItemNotFound { return failure(update, "update \(name)") }
    var q = query(name)
    q[kSecValueData as String] = data
    q[kSecAttrLabel as String] = "Minerva (\(name))"
    let status = SecItemAdd(q as CFDictionary, nil)
    return status == errSecSuccess ? nil : failure(status, "add \(name)")
  }

  private static func delete(_ name: String) -> Any? {
    let status = SecItemDelete(query(name) as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound ? nil : failure(status, "delete \(name)")
  }
}
