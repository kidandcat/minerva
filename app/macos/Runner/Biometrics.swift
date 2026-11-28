import FlutterMacOS
import LocalAuthentication

/// Touch ID, to confirm an order is the owner's when Minerva is not sure of their voice
/// (lib/voice/biometrics.dart).
///
/// Method channel `minerva/auth`:
///   available                                  -> Bool   Touch ID can be asked for now (a sensor,
///                                                        fingers enrolled, the lid open, not locked out)
///   authenticate {title, reason, fallback?, cancel} -> ok | cancel | fallback | unavailable | failed
///                                                        (the system dialog reads "Minerva is trying
///                                                        to <reason>"; fallback: the label of a
///                                                        button that chooses the PIN, none without it)
///   cancel                                              ends the check in progress (it answers cancel)
final class Biometrics: NSObject {
  private let channel: FlutterMethodChannel
  private var context: LAContext?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "minerva/auth", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "available":
      var error: NSError?
      result(LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error))
    case "authenticate":
      authenticate(
        reason: args["reason"] as? String ?? "",
        fallback: args["fallback"] as? String,
        cancel: args["cancel"] as? String,
        result)
    case "cancel":
      context?.invalidate()
      context = nil
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func authenticate(reason: String, fallback: String?, cancel: String?, _ result: @escaping FlutterResult) {
    context?.invalidate()
    let ctx = LAContext()
    context = ctx
    // An empty title hides the button.
    ctx.localizedFallbackTitle = fallback ?? ""
    if let cancel = cancel { ctx.localizedCancelTitle = cancel }
    var error: NSError?
    guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
      context = nil
      result("unavailable")
      return
    }
    ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { [weak self] ok, error in
      let answer: String
      if ok {
        answer = "ok"
      } else {
        switch (error as? LAError)?.code {
        case .userFallback: answer = "fallback"
        case .userCancel, .systemCancel, .appCancel: answer = "cancel"
        case .authenticationFailed: answer = "failed"
        default: answer = "unavailable"
        }
      }
      DispatchQueue.main.async {
        if self?.context === ctx { self?.context = nil }
        result(answer)
      }
    }
  }
}
