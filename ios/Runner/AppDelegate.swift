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
  }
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
      content.glassEffect(.regular.interactive(), in: .capsule)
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
    var glass = Glass.regular.interactive()
    if let tint { glass = glass.tint(tint) }
    return glass
  }
}
