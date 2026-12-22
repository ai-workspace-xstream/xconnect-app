import AuthenticationServices
import CryptoKit
import StoreKit
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var isRunningUnitTests: Bool {
    ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
  }

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if isRunningUnitTests {
      return true
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let messenger = engineBridge.applicationRegistrar.messenger()
    AppleStore.shared.register(messenger)
    let api = DarwinHostApiImpl(binaryMessenger: messenger)
    DarwinHostApiSetup.setUp(binaryMessenger: messenger, api: api)

    let channel = FlutterMethodChannel(name: "plus.svc.xconnect/native", binaryMessenger: messenger)
    let bundleId = Bundle.main.bundleIdentifier ?? "com.xconnect"
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return }
      switch call.method {
      case "browserSignIn":
        AppleLogin.shared.startBrowser(call.arguments as? String, result)
      case "appleSignIn":
        AppleLogin.shared.start(result)
      case "writeConfigFiles":
        self.writeConfigFiles(call: call, result: result)
      case "startNodeService", "stopNodeService", "checkNodeStatus":
        self.handleServiceControl(call: call, result: result)
      case "performAction":
        self.handlePerformAction(call: call, bundleId: bundleId, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

@MainActor
private final class AppleStore {
  static let shared = AppleStore()
  private var channel: FlutterMethodChannel?
  private var updates: Task<Void, Never>?
  private var storefrontUpdates: Task<Void, Never>?
  private var outstanding: [String: StoreKit.Transaction] = [:]

  func register(_ messenger: FlutterBinaryMessenger) {
    let bridge = FlutterMethodChannel(name: "plus.svc.xconnect/apple", binaryMessenger: messenger)
    channel = bridge
    bridge.setMethodCallHandler { call, reply in
      Task { @MainActor in
        do {
          reply(try await self.handle(call))
        } catch StoreKitError.userCancelled {
          reply("cancelled")
        } catch {
          reply(FlutterError(code: "store", message: nil, details: nil))
        }
      }
    }
    updates?.cancel()
    updates = Task {
      for await verification in StoreKit.Transaction.updates {
        if case .verified = verification {
          channel?.invokeMethod("updated", arguments: nil)
        }
      }
    }
    storefrontUpdates?.cancel()
    storefrontUpdates = Task {
      for await _ in Storefront.updates {
        channel?.invokeMethod("storefrontChanged", arguments: nil)
      }
    }
  }

  private func currentStorefrontCode() async -> String? {
    if let storefront = await Storefront.current {
      return storefront.countryCode.uppercased()
    }
    return nil
  }

  private func isMainlandChinaStorefront(_ code: String?) -> Bool {
    guard let code = code?.uppercased() else { return false }
    return code == "CHN" || code == "CN"
  }

  private enum Failure: Error { case invalid }

  private func record(_ verification: VerificationResult<StoreKit.Transaction>,
                      token: UUID, ids: [String]) throws -> [String: String]? {
    guard case .verified(let transaction) = verification else { throw Failure.invalid }
    guard ids.contains(transaction.productID), transaction.appAccountToken == token else { return nil }
    let key = verification.jwsRepresentation
    outstanding[key] = transaction
    return ["id": String(transaction.id), "jws": key]
  }

  private func handle(_ call: FlutterMethodCall) async throws -> Any {
    if call.method == "manageSubscriptions" {
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
        throw Failure.invalid
      }
      try await AppStore.showManageSubscriptions(in: scene)
      return true
    }
    if call.method == "storefront" {
      return await currentStorefrontCode() ?? ""
    }
    guard let args = call.arguments as? [String: Any] else { throw Failure.invalid }
    if call.method == "finish" {
      guard let key = args["jws"] as? String,
            let transaction = outstanding.removeValue(forKey: key) else { throw Failure.invalid }
      await transaction.finish()
      return true
    }
    guard let raw = args["token"] as? String, let token = UUID(uuidString: raw),
          let ids = args["ids"] as? [String] else { throw Failure.invalid }
    switch call.method {
    case "products":
      var activeIds = Set<String>()
      var foreignIds = Set<String>()
      for await value in StoreKit.Transaction.currentEntitlements {
        guard case .verified(let transaction) = value,
              transaction.revocationDate == nil,
              ids.contains(transaction.productID) else { continue }
        if transaction.appAccountToken == token {
          activeIds.insert(transaction.productID)
        } else {
          foreignIds.insert(transaction.productID)
        }
      }
      let fetched = try await Product.products(for: ids).filter { $0.type == .autoRenewable }
      let sorted = fetched.sorted {
        (ids.firstIndex(of: $0.id) ?? Int.max) < (ids.firstIndex(of: $1.id) ?? Int.max)
      }
      return sorted.map {
        [
          "id": $0.id,
          "name": $0.displayName,
          "price": $0.displayPrice,
          "description": $0.description,
          "active": activeIds.contains($0.id) ? "true" : "false",
          "foreignBound": foreignIds.contains($0.id) ? "true" : "false",
        ]
      }
    case "purchase":
      if isMainlandChinaStorefront(await currentStorefrontCode()) {
        return "chinaStorefront"
      }
      guard ids.count == 1, let product = try await Product.products(for: ids).first,
            product.type == .autoRenewable else { throw Failure.invalid }
      switch try await product.purchase(options: [.appAccountToken(token)]) {
      case .success(let verification):
        guard let row = try record(verification, token: token, ids: ids) else { throw Failure.invalid }
        return [row]
      case .pending: return "pending"
      case .userCancelled: return "cancelled"
      @unknown default: throw Failure.invalid
      }
    case "restore", "unfinished":
      var rows = [String: [String: String]]()
      var foreignEntitlement = false
      if call.method == "restore" {
        try await AppStore.sync()
        for await value in StoreKit.Transaction.currentEntitlements {
          if case .verified(let transaction) = value,
             ids.contains(transaction.productID),
             transaction.appAccountToken != token {
            foreignEntitlement = true
            continue
          }
          if let row = try record(value, token: token, ids: ids), let id = row["id"] {
            rows[id] = row
          }
        }
      }
      for await value in StoreKit.Transaction.unfinished {
        if case .verified(let transaction) = value,
           ids.contains(transaction.productID),
           transaction.appAccountToken != token {
          foreignEntitlement = true
          continue
        }
        if let row = try record(value, token: token, ids: ids), let id = row["id"] {
          rows[id] = row
        }
      }
      if call.method == "unfinished" {
        // Read-only local StoreKit 2 entitlement reconciliation (never prompts).
        for await value in StoreKit.Transaction.currentEntitlements {
          guard case .verified(let transaction) = value,
                transaction.revocationDate == nil,
                ids.contains(transaction.productID),
                transaction.appAccountToken == token else { continue }
          let id = String(transaction.id)
          if rows[id] == nil {
            rows[id] = [
              "id": id,
              "jws": value.jwsRepresentation,
              "alreadyFinished": "true",
            ]
          }
        }
      }
      if rows.isEmpty && foreignEntitlement && call.method == "restore" {
        return "accountMismatch"
      }
      return Array(rows.values)
    default: throw Failure.invalid
    }
  }
}

@MainActor
private final class AppleLogin: NSObject, ASAuthorizationControllerDelegate,
  ASAuthorizationControllerPresentationContextProviding, ASWebAuthenticationPresentationContextProviding {
  static let shared = AppleLogin()
  private var pending: FlutterResult?
  private var anchor: UIWindow?
  private var nonce = ""
  private var controller: ASAuthorizationController?

  private var browser: ASWebAuthenticationSession?

  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    anchor ?? UIWindow()
  }

  func startBrowser(_ address: String?, _ result: @escaping FlutterResult) {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let window = scenes.first(where: { $0.activationState == .foregroundActive })?.windows.first(where: { $0.isKeyWindow })
      ?? scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow })
    guard pending == nil, let url = URL(string: address ?? ""),
          url.scheme == "https", url.host == "accounts.svc.plus", url.user == nil,
          url.port == nil, ["/api/auth/oauth/mobile/google", "/api/auth/oauth/mobile/github", "/api/auth/oauth/mobile/apple"].contains(url.path),
          let window else {
      result(FlutterError(code: "unavailable", message: nil, details: nil))
      return
    }
    pending = result
    anchor = window
    let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "plus.svc.xconnect.auth") {
      [weak self] callback, error in
      DispatchQueue.main.async {
        guard let self else { return }
        if let callback {
          self.finish(callback.absoluteString)
        } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
          self.finish(nil)
        } else {
          self.finish(FlutterError(code: "browser_failed", message: nil, details: nil))
        }
      }
    }
    browser = session
    session.presentationContextProvider = self
    // Keep standard non-ephemeral ASWebAuthenticationSession for Apple web OAuth:
    // ephemeral mode breaks appleid.apple.com / idmsa.apple.com 2FA iframe focus and
    // input on iOS, whereas standard mode still allows signing in with any Global
    // Apple Account independent of the device's system iCloud account.
    session.prefersEphemeralWebBrowserSession = false
    if !session.start() {
      finish(FlutterError(code: "browser_failed", message: nil, details: nil))
    }
  }

  func start(_ result: @escaping FlutterResult) {
    guard pending == nil, let window = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) else {
      result(FlutterError(code: "unavailable", message: nil, details: nil))
      return
    }
    pending = result
    anchor = window
    nonce = UUID().uuidString + UUID().uuidString
    let request = ASAuthorizationAppleIDProvider().createRequest()
    request.requestedScopes = [.email]
    request.nonce = SHA256.hash(data: Data(nonce.utf8)).map { String(format: "%02x", $0) }.joined()
    let auth = ASAuthorizationController(authorizationRequests: [request])
    controller = auth
    auth.delegate = self
    auth.presentationContextProvider = self
    auth.performRequests()
  }

  func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
    anchor ?? UIWindow()
  }

  private func finish(_ value: Any?) {
    let callback = pending
    pending = nil
    anchor = nil
    nonce = ""
    controller = nil
    browser = nil
    callback?(value)
  }

  func authorizationController(controller: ASAuthorizationController,
    didCompleteWithAuthorization authorization: ASAuthorization) {
    guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
          let data = credential.identityToken, let token = String(data: data, encoding: .utf8)
    else {
      finish(FlutterError(code: "missing_identity", message: nil, details: nil))
      return
    }
    finish(["identityToken": token, "nonce": nonce])
  }

  func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
    if let authError = error as? ASAuthorizationError {
      if authError.code == .canceled {
        finish(nil)
      } else {
        NSLog("XConnect AppleLogin failed code=%ld", authError.code.rawValue)
        finish(FlutterError(code: "apple_authorization_failed", message: "\(authError.code.rawValue)", details: error.localizedDescription))
      }
    } else {
      NSLog("XConnect AppleLogin failed non-ASAuthorizationError: %@", String(describing: type(of: error)))
      finish(FlutterError(code: "apple_authorization_failed", message: nil, details: error.localizedDescription))
    }
  }
}
