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
      if rows.isEmpty && foreignEntitlement && call.method == "restore" {
        return "accountMismatch"
      }
      return Array(rows.values)
    default: throw Failure.invalid
    }
  }
}
