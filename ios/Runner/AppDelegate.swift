import AVFoundation
import CallKit
import Contacts
import Flutter
import SwiftUI
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "TrrnGlass") {
      TrrnGlass.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "TrrnPhone") {
      ContactsBridge.register(with: registrar.messenger())
      CallKitController.shared.register(with: registrar.messenger())
    }
  }
}

// MARK: - Contacts on this iPhone

/// "trrn/contacts" `list` returns [{name, numbers}] for every contact with a
/// phone number, after asking for access the first time.
enum ContactsBridge {
  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "trrn/contacts", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "list" else { return result(FlutterMethodNotImplemented) }
      let store = CNContactStore()
      store.requestAccess(for: .contacts) { granted, error in
        guard granted else {
          DispatchQueue.main.async {
            result(FlutterError(code: "denied", message: error?.localizedDescription, details: nil))
          }
          return
        }
        // Enumerating can be slow on big address books: keep it off the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
          var list: [[String: Any]] = []
          let keys: [CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
          ]
          let request = CNContactFetchRequest(keysToFetch: keys)
          do {
            try store.enumerateContacts(with: request) { contact, _ in
              let numbers = contact.phoneNumbers.map { $0.value.stringValue }
              if numbers.isEmpty { return }
              let name = CNContactFormatter.string(from: contact, style: .fullName)
                ?? (contact.organizationName.isEmpty ? numbers[0] : contact.organizationName)
              list.append(["name": name, "numbers": numbers])
            }
            DispatchQueue.main.async { result(list) }
          } catch {
            DispatchQueue.main.async {
              result(FlutterError(code: "failed", message: error.localizedDescription, details: nil))
            }
          }
        }
      }
    }
  }
}

// MARK: - CallKit

/// Shows the SIM phone's calls in the iPhone's own call screen.
///
/// Dart -> native ("trrn/callkit"): incoming {number, name}, outgoing
/// {number, name}, active, ended. Native -> Dart: answer, end (the user
/// answered, declined or hung up in the call screen).
///
/// Call audio stays on the SIM phone for now, so the audio session is not
/// configured for streaming; CallKit's activate/deactivate callbacks are
/// handled but do nothing.
final class CallKitController: NSObject, CXProviderDelegate {
  static let shared = CallKitController()

  private let provider: CXProvider
  private let controller = CXCallController()
  private var channel: FlutterMethodChannel?

  private var current: UUID?
  private var outgoing = false
  private var connected = false

  override init() {
    let config = CXProviderConfiguration()
    config.supportsVideo = false
    config.includesCallsInRecents = true
    config.maximumCallGroups = 1
    config.maximumCallsPerCallGroup = 1
    config.supportedHandleTypes = [.phoneNumber]
    if let icon = UIImage(systemName: "simcard.fill") {
      config.iconTemplateImageData = icon.pngData()
    }
    provider = CXProvider(configuration: config)
    super.init()
    provider.setDelegate(self, queue: nil)
  }

  func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "trrn/callkit", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      let args = call.arguments as? [String: Any] ?? [:]
      let number = args["number"] as? String ?? ""
      let name = args["name"] as? String ?? ""
      switch call.method {
      case "incoming": self.reportIncoming(number: number, name: name, result: result)
      case "outgoing": self.startOutgoing(number: number, name: name, result: result)
      case "active":
        self.hostActive()
        result(nil)
      case "ended":
        self.hostEnded()
        result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  private func update(number: String, name: String) -> CXCallUpdate {
    let update = CXCallUpdate()
    update.remoteHandle = CXHandle(type: .phoneNumber, value: number)
    update.localizedCallerName = name.isEmpty || name == number ? nil : name
    update.hasVideo = false
    update.supportsHolding = false
    update.supportsGrouping = false
    update.supportsUngrouping = false
    update.supportsDTMF = false
    return update
  }

  private func reportIncoming(number: String, name: String, result: @escaping FlutterResult) {
    if current != nil { return result(nil) }
    let uuid = UUID()
    current = uuid
    outgoing = false
    connected = false
    provider.reportNewIncomingCall(with: uuid, update: update(number: number, name: name)) { [weak self] error in
      if let error {
        if self?.current == uuid { self?.current = nil }
        result(FlutterError(code: "callkit", message: error.localizedDescription, details: nil))
      } else {
        result(nil)
      }
    }
  }

  private func startOutgoing(number: String, name: String, result: @escaping FlutterResult) {
    if current != nil { return result(nil) }
    let uuid = UUID()
    current = uuid
    outgoing = true
    connected = false
    let action = CXStartCallAction(call: uuid, handle: CXHandle(type: .phoneNumber, value: number))
    action.isVideo = false
    controller.request(CXTransaction(action: action)) { [weak self] error in
      DispatchQueue.main.async {
        guard let self else { return }
        if let error {
          if self.current == uuid { self.current = nil }
          result(FlutterError(code: "callkit", message: error.localizedDescription, details: nil))
          return
        }
        // Show the contact's name instead of the bare number.
        self.provider.reportCall(with: uuid, updated: self.update(number: number, name: name))
        result(nil)
      }
    }
  }

  /// The SIM phone's call went off-hook.
  private func hostActive() {
    guard let uuid = current, !connected else { return }
    if outgoing {
      provider.reportOutgoingCall(with: uuid, connectedAt: Date())
      connected = true
    } else {
      // Answered on the SIM phone itself, not here.
      provider.reportCall(with: uuid, endedAt: Date(), reason: .answeredElsewhere)
      current = nil
    }
  }

  /// The SIM phone's call ended.
  private func hostEnded() {
    guard let uuid = current else { return }
    provider.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
    current = nil
  }

  // MARK: CXProviderDelegate

  func providerDidReset(_ provider: CXProvider) {
    current = nil
  }

  func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
    provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    connected = true
    channel?.invokeMethod("answer", arguments: nil)
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    if current == action.callUUID { current = nil }
    channel?.invokeMethod("end", arguments: nil)
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
    // The microphone in use is the SIM phone's, so there is nothing to mute here yet.
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
    action.fail()
  }

  func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    // Audio stays on the SIM phone until the ESP32 relay exists.
  }

  func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {}
}

// MARK: - Liquid Glass views shown inside Flutter
//
// Flutter draws its own UI, so it cannot produce Apple's Liquid Glass. These
// SwiftUI views are embedded as platform views ("trrn/glass-tabbar" and
// "trrn/glass-button") so the bars and buttons use the real material. On iOS
// versions before 26 they fall back to the system blur material.

enum TrrnGlass {
  static func register(with registrar: FlutterPluginRegistrar) {
    let messenger = registrar.messenger()
    registrar.register(GlassFactory(messenger: messenger, kind: .tabBar), withId: "trrn/glass-tabbar")
    registrar.register(GlassFactory(messenger: messenger, kind: .button), withId: "trrn/glass-button")
  }
}

final class GlassFactory: NSObject, FlutterPlatformViewFactory {
  enum Kind { case tabBar, button }

  private let messenger: FlutterBinaryMessenger
  private let kind: Kind

  init(messenger: FlutterBinaryMessenger, kind: Kind) {
    self.messenger = messenger
    self.kind = kind
    super.init()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    let params = args as? [String: Any] ?? [:]
    let channel = FlutterMethodChannel(name: "trrn/glass_\(viewId)", binaryMessenger: messenger)
    switch kind {
    case .tabBar: return GlassTabBarPlatformView(params: params, channel: channel)
    case .button: return GlassButtonPlatformView(params: params, channel: channel)
    }
  }
}

/// Hosts a SwiftUI view with a clear background so the glass shows what is behind it.
class GlassHost<Content: View>: NSObject, FlutterPlatformView {
  let host: UIHostingController<Content>

  init(_ root: Content) {
    host = UIHostingController(rootView: root)
    host.view.backgroundColor = .clear
    super.init()
  }

  func view() -> UIView { host.view }
}

// MARK: Tab bar

final class TabBarModel: ObservableObject {
  struct Item: Identifiable {
    let id: Int
    let label: String
    let symbol: String
    let badge: Int
  }

  @Published var items: [Item] = []
  @Published var selected = 0

  func update(_ params: [String: Any]) {
    let raw = params["items"] as? [[String: Any]] ?? []
    items = raw.enumerated().map { index, item in
      Item(
        id: index,
        label: item["label"] as? String ?? "",
        symbol: item["symbol"] as? String ?? "circle",
        badge: item["badge"] as? Int ?? 0
      )
    }
    selected = params["selected"] as? Int ?? selected
  }
}

struct GlassTabBar: View {
  @ObservedObject var model: TabBarModel
  let onSelect: (Int) -> Void

  var body: some View {
    HStack(spacing: 4) {
      ForEach(model.items) { item in
        Button {
          model.selected = item.id
          onSelect(item.id)
        } label: {
          VStack(spacing: 2) {
            Image(systemName: item.symbol)
              .font(.system(size: 20, weight: .medium))
              .overlay(alignment: .topTrailing) {
                if item.badge > 0 {
                  Text("\(item.badge)")
                    .font(.caption2.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .background(Capsule().fill(.red))
                    .offset(x: 10, y: -6)
                }
              }
            Text(item.label).font(.caption2)
          }
          .frame(maxWidth: .infinity, minHeight: 50)
          .foregroundStyle(model.selected == item.id ? Color.accentColor : Color.primary)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .modifier(GlassCapsule())
    .padding(.horizontal, 2)
  }
}

final class GlassTabBarPlatformView: GlassHost<GlassTabBar> {
  private let model = TabBarModel()
  private let channel: FlutterMethodChannel

  init(params: [String: Any], channel: FlutterMethodChannel) {
    self.channel = channel
    model.update(params)
    let bar = GlassTabBar(model: model) { index in
      channel.invokeMethod("select", arguments: index)
    }
    super.init(bar)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "update", let params = call.arguments as? [String: Any] {
        self?.model.update(params)
      }
      result(nil)
    }
  }
}

// MARK: Button

final class ButtonModel: ObservableObject {
  @Published var label = ""
  @Published var symbol = ""
  @Published var tint: String = "none" // none | green | red | accent
  @Published var round = false
  @Published var enabled = true

  func update(_ params: [String: Any]) {
    label = params["label"] as? String ?? ""
    symbol = params["symbol"] as? String ?? ""
    tint = params["tint"] as? String ?? "none"
    round = params["round"] as? Bool ?? false
    enabled = params["enabled"] as? Bool ?? true
  }

  var tintColor: Color? {
    switch tint {
    case "green": return .green
    case "red": return .red
    case "accent": return .accentColor
    default: return nil
    }
  }
}

struct GlassButton: View {
  @ObservedObject var model: ButtonModel
  let onTap: () -> Void

  var body: some View {
    Button(action: onTap) {
      HStack(spacing: 8) {
        if !model.symbol.isEmpty {
          Image(systemName: model.symbol).font(.system(size: model.round ? 28 : 18, weight: .semibold))
        }
        if !model.round && !model.label.isEmpty {
          Text(model.label).font(.body.weight(.semibold))
        }
      }
      .foregroundStyle(model.tintColor == nil ? Color.primary : Color.white)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!model.enabled)
    .opacity(model.enabled ? 1 : 0.45)
    .modifier(GlassShape(round: model.round, tint: model.tintColor))
  }
}

final class GlassButtonPlatformView: GlassHost<GlassButton> {
  private let model = ButtonModel()

  init(params: [String: Any], channel: FlutterMethodChannel) {
    model.update(params)
    let button = GlassButton(model: model) {
      channel.invokeMethod("tap", arguments: nil)
    }
    super.init(button)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "update", let params = call.arguments as? [String: Any] {
        self?.model.update(params)
      }
      result(nil)
    }
  }
}

// MARK: Glass material

/// Real Liquid Glass on iOS 26 and later; the system blur material before that.
struct GlassCapsule: ViewModifier {
  func body(content: Content) -> some View {
    if #available(iOS 26.0, *) {
      content.glassEffect(.clear.interactive(), in: .capsule)
    } else {
      content.background(.ultraThinMaterial, in: Capsule())
    }
  }
}

struct GlassShape: ViewModifier {
  let round: Bool
  let tint: Color?

  func body(content: Content) -> some View {
    if #available(iOS 26.0, *) {
      if round {
        content.glassEffect(glass, in: .circle)
      } else {
        content.glassEffect(glass, in: .capsule)
      }
    } else {
      let fill = tint.map { AnyShapeStyle($0.opacity(0.85)) } ?? AnyShapeStyle(.ultraThinMaterial)
      if round {
        content.background(fill, in: Circle())
      } else {
        content.background(fill, in: Capsule())
      }
    }
  }

  @available(iOS 26.0, *)
  private var glass: Glass {
    var glass = Glass.clear.interactive()
    if let tint { glass = glass.tint(tint) }
    return glass
  }
}
