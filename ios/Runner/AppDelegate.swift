import AVFoundation
import AVKit
import CallKit
import Contacts
import CoreBluetooth
import CryptoKit
import Flutter
import SwiftUI
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate {
  /// One engine for the whole app, started at launch, so Dart also runs when
  /// iOS launches Trrn in the background (Bluetooth wake) with no screen.
  /// SceneDelegate shows it when a window appears.
  lazy var flutterEngine = FlutterEngine(name: "trrn")

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Must exist right at launch for Core Bluetooth state restoration.
    BleLink.shared.setUp()
    flutterEngine.run()
    registerPlugins(flutterEngine)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func registerPlugins(_ registry: FlutterPluginRegistry) {
    GeneratedPluginRegistrant.register(with: registry)
    if let registrar = registry.registrar(forPlugin: "TrrnGlass") {
      TrrnGlass.register(with: registrar)
    }
    if let registrar = registry.registrar(forPlugin: "TrrnPhone") {
      BleLink.shared.register(with: registrar.messenger())
      ContactsBridge.register(with: registrar.messenger())
      CallKitController.shared.register(with: registrar.messenger())
      SimSettingsBridge.register(with: registrar.messenger())
      ChatController.shared.register(with: registrar.messenger())
      InCallController.shared.register(with: registrar.messenger())
      VoiceEngine.shared.register(with: registrar.messenger())
      RecordingsBridge.shared.register(with: registrar.messenger())
    }
  }
}

// MARK: - Contacts on this iPhone

/// Closes the keyboard of whichever native text field has it.
func hideKeyboard() {
  UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

/// "trrn/contacts" `list` returns [{name, numbers}] for every contact with a
/// phone number, after asking for access the first time.
enum ContactsBridge {
  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "trrn/contacts", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      if call.method == "hideKeyboard" {
        hideKeyboard()
        return result(nil)
      }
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

// MARK: - In-call screen

final class InCallModel: ObservableObject {
  struct AudioRoute: Identifiable, Hashable {
    let id: String
    let name: String
    let symbol: String
    let isSpeaker: Bool
    let portUid: String?
    let selected: Bool
  }

  @Published var name = ""
  @Published var number = ""
  @Published var sim = ""
  @Published var status = ""
  @Published var started: Date?
  @Published var controls = false
  @Published var muted = false
  @Published var held = false
  @Published var canHold = false
  @Published var recording = false
  @Published var canRecord = false
  @Published var speaker = false
  @Published var routes: [AudioRoute] = []
  @Published var routeSymbol = "iphone"
  @Published var routeLabel = "الصوت"
  @Published var routeActive = false
  @Published var keypad = false
  @Published var typed = ""

  private var routeObserver: NSObjectProtocol?

  init() {
    syncAudioRoute()
    routeObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.syncAudioRoute()
    }
  }

  deinit {
    if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
  }

  func update(_ p: [String: Any]) {
    if let v = p["name"] as? String { name = v }
    if let v = p["number"] as? String { number = v }
    if let v = p["sim"] as? String { sim = v }
    if let v = p["status"] as? String { status = v }
    if let v = p["started"] as? NSNumber {
      started = v.doubleValue > 0 ? Date(timeIntervalSince1970: v.doubleValue / 1000) : nil
    }
    if let v = p["controls"] as? Bool { controls = v }
    if let v = p["muted"] as? Bool { muted = v }
    if let v = p["held"] as? Bool { held = v }
    if let v = p["canHold"] as? Bool { canHold = v }
    if let v = p["recording"] as? Bool { recording = v }
    if let v = p["canRecord"] as? Bool { canRecord = v }
    syncAudioRoute()
  }

  func syncAudioRoute() {
    let session = AVAudioSession.sharedInstance()
    let currentOut = session.currentRoute.outputs.first
    let isSpeaker = currentOut?.portType == .builtInSpeaker
    let externalActive = currentOut != nil
      && currentOut?.portType != .builtInReceiver
      && currentOut?.portType != .builtInSpeaker

    var list: [AudioRoute] = [
      AudioRoute(
        id: "earpiece",
        name: "آيفون",
        symbol: "iphone",
        isSpeaker: false,
        portUid: nil,
        selected: !isSpeaker && !externalActive
      ),
      AudioRoute(
        id: "speaker",
        name: "سبيكر",
        symbol: "speaker.wave.2.fill",
        isSpeaker: true,
        portUid: nil,
        selected: isSpeaker
      ),
    ]
    for port in session.availableInputs ?? [] where port.portType != .builtInMic {
      let sym = Self.symbol(for: port)
      let isCurrent = !isSpeaker && (
        session.currentRoute.inputs.first?.uid == port.uid
          || (externalActive && currentOut?.portName == port.portName)
      )
      list.append(AudioRoute(
        id: port.uid,
        name: port.portName,
        symbol: sym,
        isSpeaker: false,
        portUid: port.uid,
        selected: isCurrent
      ))
    }

    speaker = isSpeaker
    routes = list
    routeActive = isSpeaker || externalActive
    if isSpeaker {
      routeSymbol = "speaker.wave.2.fill"
      routeLabel = "سبيكر"
    } else if externalActive, let out = currentOut {
      routeSymbol = Self.symbol(for: out)
      routeLabel = out.portName
    } else {
      routeSymbol = "iphone"
      routeLabel = "الصوت"
    }
  }

  func toggleSpeaker() {
    let session = AVAudioSession.sharedInstance()
    if speaker {
      try? session.overrideOutputAudioPort(.none)
    } else {
      if let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
        try? session.setPreferredInput(mic)
      }
      try? session.overrideOutputAudioPort(.speaker)
    }
    syncAudioRoute()
  }

  func selectRoute(_ route: AudioRoute) {
    let session = AVAudioSession.sharedInstance()
    if route.isSpeaker {
      if let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
        try? session.setPreferredInput(mic)
      }
      try? session.overrideOutputAudioPort(.speaker)
    } else if let uid = route.portUid,
              let port = session.availableInputs?.first(where: { $0.uid == uid }) {
      try? session.overrideOutputAudioPort(.none)
      try? session.setPreferredInput(port)
    } else {
      try? session.overrideOutputAudioPort(.none)
      if let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
        try? session.setPreferredInput(mic)
      }
    }
    syncAudioRoute()
  }

  private static func symbol(for port: AVAudioSessionPortDescription) -> String {
    if port.portName.localizedCaseInsensitiveContains("airpods") { return "airpodspro" }
    if port.portType == .bluetoothHFP || port.portType == .bluetoothA2DP || port.portType == .bluetoothLE {
      return "headphones"
    }
    if port.portType == .carAudio { return "car.fill" }
    return "headphones"
  }
}

/// The Phone app's in-call screen: name, timer, a grid of round glass
/// buttons (mute, keypad, speaker, audio route, hold) and the red end button.
struct InCallView: View {
  @ObservedObject var model: InCallModel
  let send: (String, Any?) -> Void

  var body: some View {
    ZStack {
      LinearGradient(colors: [Color(white: 0.16), Color(white: 0.05)], startPoint: .top, endPoint: .bottom)
        .ignoresSafeArea()
      VStack(spacing: 0) {
        header.padding(.top, 48)
        Spacer()
        // Buttons and keypad sit low, just above the end button, within thumb reach.
        Group {
          if model.keypad { keypad } else { grid }
        }
        .padding(.bottom, 32)
        endButton.padding(.bottom, 40)
      }
      .padding(.horizontal, 24)
    }
    .preferredColorScheme(.dark)
    .environment(\.layoutDirection, .rightToLeft)
  }

  private var header: some View {
    VStack(spacing: 6) {
      if model.keypad && !model.typed.isEmpty {
        Text(model.typed)
          .font(.system(size: 34, weight: .light))
          .environment(\.layoutDirection, .leftToRight)
          .lineLimit(1)
      } else {
        Text(model.name.isEmpty ? model.number : model.name)
          .font(.system(size: 32, weight: .regular))
          .lineLimit(1)
          .minimumScaleFactor(0.6)
      }
      TimelineView(.periodic(from: .now, by: 1)) { context in
        Text(statusLine(context.date))
          .font(.body)
          .foregroundStyle(.secondary)
          .monospacedDigit()
      }
      Text(model.sim.isEmpty ? "عن طريق Trrn" : "عن طريق Trrn · \(model.sim)")
        .font(.footnote)
        .foregroundStyle(.secondary)
      if model.recording {
        HStack(spacing: 6) {
          Circle().fill(Color.red).frame(width: 8, height: 8)
          Text("جاري التسجيل")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.red)
        }
        .padding(.top, 2)
      }
    }
  }

  private func statusLine(_ now: Date) -> String {
    if model.held { return "على الانتظار" }
    guard let started = model.started else { return model.status }
    let s = max(0, Int(now.timeIntervalSince(started)))
    return s >= 3600
      ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
      : String(format: "%02d:%02d", s / 60, s % 60)
  }

  private var grid: some View {
    VStack(spacing: 18) {
      // Three columns, two rows, all cells the same size, like the Phone app.
      LazyVGrid(columns: Array(repeating: GridItem(.fixed(86), spacing: 26), count: 3), spacing: 20) {
        CallButton(symbol: model.muted ? "mic.slash.fill" : "mic.slash", label: "كتم",
                   on: model.muted, enabled: model.controls) {
          model.muted.toggle()
          send("mute", model.muted)
        }
        CallButton(symbol: "circle.grid.3x3.fill", label: "لوحة الأرقام", on: false, enabled: model.controls) {
          model.keypad = true
        }
        CallButton(symbol: "speaker.wave.2.fill", label: "سبيكر", on: model.speaker, enabled: true) {
          model.toggleSpeaker()
        }
        VStack(spacing: 8) {
          Menu {
            ForEach(model.routes) { route in
              Button {
                model.selectRoute(route)
              } label: {
                if route.selected {
                  Label(route.name, systemImage: "checkmark")
                } else {
                  Label(route.name, systemImage: route.symbol)
                }
              }
            }
          } label: {
            Image(systemName: model.routeSymbol)
              .font(.system(size: 28, weight: .medium))
              .foregroundStyle(model.routeActive ? Color.black : Color.white)
              .frame(width: 76, height: 76)
              .background(Circle().fill(model.routeActive ? Color.white : Color.clear))
              .contentShape(Circle())
          }
          .modifier(GlassShape(round: true, tint: nil))
          Text(model.routeLabel).font(.footnote).lineLimit(1)
        }
        // Always in the same place; greyed out when the call cannot be held.
        CallButton(symbol: "pause.fill", label: "انتظار", on: model.held, enabled: model.controls && model.canHold) {
          model.held.toggle()
          send("hold", model.held)
        }
        CallButton(
          symbol: model.recording ? "record.circle.fill" : "record.circle",
          label: model.recording ? "بيسجل" : "تسجيل",
          on: model.recording,
          enabled: model.canRecord
        ) {
          send("record", !model.recording)
        }
      }
      if !model.controls {
        Text("الكتم ولوحة الأرقام محتاجين طريقة الصوت الأساسية أو الروت على تليفون الخط")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
    }
  }

  private var keypad: some View {
    let keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"]
    return VStack(spacing: 16) {
      LazyVGrid(columns: Array(repeating: GridItem(.fixed(78), spacing: 24), count: 3), spacing: 14) {
        ForEach(keys, id: \.self) { key in
          Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            model.typed += key
            send("dtmf", key)
          } label: {
            Text(key)
              .font(.system(size: 34))
              .foregroundStyle(.white)
              .frame(width: 78, height: 78)
              .contentShape(Circle())
          }
          .buttonStyle(.plain)
          .modifier(GlassShape(round: true, tint: nil))
        }
      }
      .environment(\.layoutDirection, .leftToRight)
      // The digits stay for the whole call, like the Phone app.
      Button("إخفاء") {
        model.keypad = false
      }
      .font(.body.weight(.semibold))
      .foregroundStyle(.white)
    }
  }

  private var endButton: some View {
    Button { send("end", nil) } label: {
      Image(systemName: "phone.down.fill")
        .font(.system(size: 30, weight: .semibold))
        .foregroundStyle(.white)
        .frame(width: 78, height: 78)
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .modifier(GlassShape(round: true, tint: .red))
  }
}

struct CallButton: View {
  let symbol: String
  let label: String
  let on: Bool
  let enabled: Bool
  let action: () -> Void

  var body: some View {
    VStack(spacing: 8) {
      Button(action: action) {
        Image(systemName: symbol)
          .font(.system(size: 28, weight: .medium))
          .foregroundStyle(on ? Color.black : Color.white)
          .frame(width: 76, height: 76)
          .background(Circle().fill(on ? Color.white : Color.clear))
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .modifier(GlassShape(round: true, tint: nil))
      .disabled(!enabled)
      .opacity(enabled ? 1 : 0.4)
      Text(label).font(.footnote).lineLimit(1).foregroundStyle(enabled ? .primary : .secondary)
    }
  }
}

/// Shows [InCallView] full screen while the SIM phone's call is active.
/// "trrn/incall": Dart -> native `show` / `update` (payload), `hide`;
/// native -> Dart `mute` bool, `hold` bool, `dtmf` digit, `end`.
final class InCallController {
  static let shared = InCallController()

  private var channel: FlutterMethodChannel?
  private var model: InCallModel?
  private weak var host: UIViewController?

  func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "trrn/incall", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "show": self.show(args)
      case "update": self.model?.update(args)
      case "hide": self.hide()
      default: return result(FlutterMethodNotImplemented)
      }
      result(nil)
    }
  }

  private func show(_ args: [String: Any]) {
    if let model {
      model.update(args)
      return
    }
    let model = InCallModel()
    model.update(args)
    self.model = model
    let view = InCallView(model: model) { [weak self] method, value in
      self?.channel?.invokeMethod(method, arguments: value)
    }
    let controller = UIHostingController(rootView: view)
    controller.modalPresentationStyle = .fullScreen
    controller.modalTransitionStyle = .crossDissolve
    guard let root = SimSettingsBridge.topController() else { return }
    root.present(controller, animated: true)
    host = controller
  }

  private func hide() {
    host?.dismiss(animated: true)
    host = nil
    model = nil
  }

  func refreshRoute() {
    model?.syncAudioRoute()
  }
}

// MARK: - Call recordings (dir, playback, share)

final class RecordingsBridge: NSObject, AVAudioPlayerDelegate {
  static let shared = RecordingsBridge()

  private var channel: FlutterMethodChannel?
  private var player: AVAudioPlayer?

  func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "trrn/recordings", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "dir":
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let recDir = docs.appendingPathComponent("recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        result(recDir.path)
      case "play":
        let path = args["path"] as? String ?? ""
        self.stopPlayer()
        do {
          let session = AVAudioSession.sharedInstance()
          try? session.setCategory(.playback, mode: .default)
          try? session.setActive(true)
          let p = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
          p.delegate = self
          p.prepareToPlay()
          p.play()
          self.player = p
          result(Int(p.duration * 1000))
        } catch {
          result(FlutterError(code: "play_failed", message: error.localizedDescription, details: nil))
        }
      case "pause":
        self.player?.pause()
        result(true)
      case "resume":
        self.player?.play()
        result(true)
      case "stopPlay":
        self.stopPlayer()
        result(true)
      case "seek":
        let ms = args["ms"] as? Int ?? 0
        self.player?.currentTime = Double(ms) / 1000.0
        result(true)
      case "position":
        result(Int((self.player?.currentTime ?? 0) * 1000))
      case "share":
        let path = args["path"] as? String ?? ""
        let url = URL(fileURLWithPath: path)
        guard let root = SimSettingsBridge.topController() else { return result(false) }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
          pop.sourceView = root.view
          pop.sourceRect = CGRect(x: root.view.bounds.midX, y: root.view.bounds.midY, width: 1, height: 1)
        }
        root.present(vc, animated: true)
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func stopPlayer() {
    player?.stop()
    player = nil
  }

  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    self.player = nil
    DispatchQueue.main.async { [weak self] in
      self?.channel?.invokeMethod("playbackEnded", arguments: nil)
    }
  }
}

// MARK: - Call audio

/// Plays the other person's voice (16 kHz mono PCM16 frames from the SIM
/// phone) and sends this iPhone's microphone back, inside the audio session
/// CallKit activates for the call (voice chat mode, with echo cancellation).
///
/// "trrn/voice": Dart -> native `start`, `stop`, `play` (bytes);
/// native -> Dart `mic` (bytes, 20 ms frames).
final class VoiceEngine {
  static let shared = VoiceEngine()
  static let sampleRate: Double = 16000
  static let frameBytes = 640

  private var channel: FlutterMethodChannel?
  private var engine: AVAudioEngine?
  private var player: AVAudioSourceNode?
  private let jitter = JitterBuffer()
  private var statsTimer: Timer?
  private var micSent = 0
  private var micPeak: Int16 = 0
  private var converter: AVAudioConverter?
  private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
  private let micFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
  private var pending = Data()
  private var wanted = false
  private var sessionActive = false
  private var captureMic = false
  private var activeInputFormat: AVAudioFormat?

  func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "trrn/voice", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      switch call.method {
      case "start":
        self.captureMic = (call.arguments as? [String: Any])?["mic"] as? Bool ?? false
        print("[TrrnVoice] start requested, mic=\(self.captureMic)")
        self.wanted = true
        self.retries = 0
        self.startIfReady()
      case "stop":
        self.wanted = false
        self.stopEngine()
        self.captureMic = false
      case "play":
        if let data = call.arguments as? FlutterStandardTypedData { self.play(data.data) }
      default:
        return result(FlutterMethodNotImplemented)
      }
      result(nil)
    }
  }

  /// CallKit wants the category set before it activates the session.
  static func configureSession() {
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
    try? session.setPreferredSampleRate(48000)
    try? session.setPreferredIOBufferDuration(0.02)
  }

  private var played = 0
  private var captured = 0

  func sessionActivated() {
    print("[TrrnVoice] CallKit audio session activated")
    sessionActive = true
    DispatchQueue.main.async {
      InCallController.shared.refreshRoute()
    }
    startIfReady()
  }

  func sessionDeactivated() {
    print("[TrrnVoice] CallKit audio session deactivated")
    sessionActive = false
    stopEngine()
  }

  private var configObserver: NSObjectProtocol?

  private func startIfReady() {
    guard wanted, engine == nil else { return }
    print("[TrrnVoice] starting engine, CallKit session active=\(sessionActive)")
    if !sessionActive {
      if CallKitController.shared.hasActiveCall {
        // CallKit owns the audio session; wait for provider(_:didActivate:).
        print("[TrrnVoice] waiting for CallKit audio session activation")
        return
      }
      // No CallKit call (e.g. joined an already-active call): activate it ourselves.
      VoiceEngine.configureSession()
      do { try AVAudioSession.sharedInstance().setActive(true) } catch {
        print("[TrrnVoice] could not activate the audio session: \(error)")
        return
      }
    }
    let engine = AVAudioEngine()
    // The other person's voice is pulled from the jitter buffer at the
    // hardware's pace, so network bursts and gaps do not reach the speaker.
    let buffer = jitter
    buffer.reset()
    let player = AVAudioSourceNode(format: playFormat) { _, _, frameCount, audioBufferList in
      let list = UnsafeMutableAudioBufferListPointer(audioBufferList)
      if let data = list.first?.mData {
        buffer.pull(data.assumingMemoryBound(to: Float.self), count: Int(frameCount))
      }
      return noErr
    }
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: playFormat)

    // The microphone is only captured when the SIM phone can put it into the
    // call (the ESP32 board). Touching the input node (and voice processing)
    // makes CallKit's route reconfigure the engine again and again.
    var inputFormat: AVAudioFormat?
    if captureMic {
      let input = engine.inputNode
      // Echo cancellation, so the caller does not hear themselves from the
      // iPhone's earpiece. Set once, before the engine starts; the
      // configuration change it causes does not restart a running engine.
      try? input.setVoiceProcessingEnabled(true)
      let format = input.outputFormat(forBus: 0)
      // While CallKit is still switching routes the hardware can report an
      // empty format; installing a tap with it crashes, so wait and retry.
      guard format.sampleRate > 0, format.channelCount > 0 else {
        print("[TrrnVoice] input not ready (\(format)), retrying")
        retryLater()
        return
      }
      converter = AVAudioConverter(from: format, to: micFormat)
      input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 50), format: format) { [weak self] buffer, _ in
        self?.capture(buffer)
      }
      inputFormat = format
      activeInputFormat = format
    }
    // A route change can stop the engine or change the mic format (e.g. earpiece -> Bluetooth): rebuild it.
    configObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
    ) { [weak self] _ in
      guard let self, let engine = self.engine else { return }
      let formatChanged = self.captureMic && self.activeInputFormat != nil
        && engine.inputNode.outputFormat(forBus: 0) != self.activeInputFormat
      print("[TrrnVoice] engine configuration changed, running=\(engine.isRunning), formatChanged=\(formatChanged)")
      if !engine.isRunning || formatChanged {
        self.stopEngine()
        self.retryLater()
      }
    }
    do {
      try engine.start()
      self.engine = engine
      self.player = player
      print("[TrrnVoice] engine running=\(engine.isRunning), mic=\(inputFormat != nil), output \(engine.outputNode.outputFormat(forBus: 0)), route \(AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue))")
      if !engine.isRunning {
        stopEngine()
        retryLater()
      }
    } catch {
      print("[TrrnVoice] engine start failed: \(error)")
      if captureMic { engine.inputNode.removeTap(onBus: 0) }
      if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
      configObserver = nil
      retryLater()
    }
  }

  private func restart() {
    stopEngine()
    retryLater()
  }

  private var retries = 0

  /// Starts the engine again shortly (at most 20 tries per start request).
  private func retryLater() {
    guard wanted, retries < 20 else { return }
    retries += 1
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      self?.startIfReady()
    }
  }

  private func stopEngine() {
    if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    configObserver = nil
    guard let engine else { return }
    if converter != nil { engine.inputNode.removeTap(onBus: 0) }
    engine.stop()
    statsTimer?.invalidate()
    statsTimer = nil
    self.engine = nil
    player = nil
    converter = nil
    activeInputFormat = nil
    pending.removeAll()
  }

  private func capture(_ buffer: AVAudioPCMBuffer) {
    guard let converter else { return }
    let ratio = VoiceEngine.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
    guard let out = AVAudioPCMBuffer(pcmFormat: micFormat, frameCapacity: capacity) else { return }
    var fed = false
    var error: NSError?
    converter.convert(to: out, error: &error) { _, status in
      if fed {
        status.pointee = .noDataNow
        return nil
      }
      fed = true
      status.pointee = .haveData
      return buffer
    }
    guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData else { return }
    pending.append(Data(bytes: samples[0], count: Int(out.frameLength) * 2))
    captured += 1
    if captured % 250 == 0 { print("[TrrnVoice] mic buffers: \(captured)") }
    for i in 0..<Int(out.frameLength) {
      let v = samples[0][i]
      let a = v == Int16.min ? Int16.max : abs(v)
      if a > micPeak { micPeak = a }
    }
    while pending.count >= VoiceEngine.frameBytes {
      let frame = pending.prefix(VoiceEngine.frameBytes)
      pending.removeFirst(VoiceEngine.frameBytes)
      micSent += 1
      let data = FlutterStandardTypedData(bytes: Data(frame))
      DispatchQueue.main.async { [weak self] in
        self?.channel?.invokeMethod("mic", arguments: data)
      }
    }
  }

  private func play(_ data: Data) {
    played += 1
    guard let engine else { return }
    if !engine.isRunning {
      // Stopped underneath us (interruption, route change): start again.
      restart()
      return
    }
    jitter.push(data)
    if statsTimer == nil {
      statsTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
        self?.logStats()
      }
    }
  }

  /// Every 5 s during a call ([TrrnVoice] in the console): what the jitter
  /// buffer saw, and what the microphone sent.
  private func logStats() {
    let s = jitter.takeStats()
    print("[TrrnVoice] 5s: rx \(s.frames) frames, max gap \(s.maxGapMs)ms, underruns \(s.underruns), concealed \(s.concealMs)ms, silence \(s.silenceMs)ms, dropped \(s.droppedMs)ms, depth \(s.depthMs)ms, target \(s.targetMs)ms; mic sent \(micSent) frames, peak \(micPeak)")
    micSent = 0
    micPeak = 0
  }
}

/// Audio from the network waits here until it has the target delay, then
/// plays at the hardware's pace. A gap is covered by repeating the last 20 ms
/// more quietly each time, then silence; the target follows how bursty the
/// network is (60-280 ms). 16 kHz mono PCM16 in, Float out.
final class JitterBuffer {
  private let lock = NSLock()
  private let rate = 16
  private var ring = [Int16](repeating: 0, count: 16000)
  private var head = 0
  private var fill = 0
  private var playing = false
  private var targetMs = 80
  private var last = [Float](repeating: 0, count: 320)
  private var lastPos = 0
  private var concealed = 0
  private var lastArrival: CFTimeInterval = 0
  private var windowStart: CFTimeInterval = 0
  private var windowMaxGap = 0
  private var dry = false
  private var concealSamples = 0
  private var silenceSamples = 0

  struct Stats { var frames = 0, maxGapMs = 0, underruns = 0, concealMs = 0, silenceMs = 0, droppedMs = 0, depthMs = 0, targetMs = 0 }
  private var stats = Stats()

  func reset() {
    lock.lock(); defer { lock.unlock() }
    head = 0; fill = 0; playing = false; concealed = 0; lastArrival = 0; dry = false
    for i in 0..<last.count { last[i] = 0 }
  }

  func push(_ data: Data) {
    let now = CACurrentMediaTime()
    lock.lock(); defer { lock.unlock() }
    stats.frames += 1
    if lastArrival > 0 {
      let gap = Int((now - lastArrival) * 1000)
      stats.maxGapMs = max(stats.maxGapMs, gap)
      windowMaxGap = max(windowMaxGap, gap)
    }
    lastArrival = now
    if now - windowStart > 2 {
      // Grow at once, shrink slowly.
      let t = min(280, max(60, windowMaxGap + 20))
      targetMs = t > targetMs ? t : (targetMs * 7 + t) / 8
      windowStart = now
      windowMaxGap = 0
    }
    let count = data.count / 2
    // Too much delay built up: drop just the oldest excess, so a burst after
    // a long gap costs a short cut instead of a big jump.
    let limit = min(ring.count, (targetMs + 250) * rate)
    if fill + count > limit {
      let drop = min(fill, fill + count - limit)
      head = (head + drop) % ring.count
      fill -= drop
      stats.droppedMs += drop / rate
    }
    data.withUnsafeBytes { raw in
      let src = raw.bindMemory(to: Int16.self)
      var tail = (head + fill) % ring.count
      for i in 0..<count where fill < ring.count {
        ring[tail] = Int16(littleEndian: src[i])
        tail = (tail + 1) % ring.count
        fill += 1
      }
    }
  }

  func pull(_ out: UnsafeMutablePointer<Float>, count: Int) {
    lock.lock(); defer { lock.unlock() }
    if !playing && fill >= targetMs * rate { playing = true }
    var i = 0
    if playing {
      // More delay than needed (after a burst): play slightly fast by
      // skipping one sample in 64 until back near the target.
      let draining = fill > (targetMs + 60) * rate
      while i < count && fill > 0 {
        if draining && i % 64 == 63 && fill > 1 {
          head = (head + 1) % ring.count
          fill -= 1
        }
        let v = Float(ring[head]) / 32768
        out[i] = v
        last[lastPos] = v
        lastPos = (lastPos + 1) % last.count
        head = (head + 1) % ring.count
        fill -= 1
        i += 1
      }
      if i > 0 { concealed = 0 }
      if i < count {
        // Ran dry: wait for the target delay again before playing.
        playing = false
        dry = true
        stats.underruns += 1
      }
    }
    var concealedNow = 0
    var silentNow = 0
    while i < count {
      // Up to 80 ms of the last 20 ms, halving each time; then silence.
      if concealed < 4 * last.count {
        let gain = Float(1) / Float(1 << (concealed / last.count + 1))
        out[i] = last[(lastPos + concealed) % last.count] * gain
        concealed += 1
        concealedNow += 1
      } else {
        out[i] = 0
        silentNow += 1
      }
      i += 1
    }
    // Count only gaps in a running call, not the wait before it starts. The
    // render asks for 48 kHz-based sizes converted to 16 kHz, so samples/16 = ms.
    if dry {
      concealSamples += concealedNow
      silenceSamples += silentNow
      stats.concealMs = concealSamples / rate
      stats.silenceMs = silenceSamples / rate
    }
    if playing { dry = false }
  }

  func takeStats() -> Stats {
    lock.lock(); defer { lock.unlock() }
    var s = stats
    s.depthMs = fill / rate
    s.targetMs = targetMs
    stats = Stats()
    concealSamples = 0
    silenceSamples = 0
    return s
  }
}

// MARK: - Bluetooth LE wake channel

/// iOS suspends Trrn soon after it leaves the screen, which drops the Wi-Fi
/// link to the SIM phone. iOS does keep a Bluetooth LE connection for a
/// suspended app (background mode "bluetooth-central") and wakes it, or even
/// relaunches it after the system ended it (state restoration), when the
/// peripheral sends something. The SIM phone (BleBeacon.kt) is that
/// peripheral: it notifies "1|number" (ringing), "2|from|text" (SMS) and
/// "3|" (call ended). Trrn then rings with CallKit or shows a notification
/// right away and tells Dart to bring the Wi-Fi link back for audio and data.
///
/// Not after a force-quit: if the user swipes Trrn away, iOS stops waking
/// it until it is opened again.
///
/// "trrn/ble": Dart -> native `start {pin}`, `stop`;
/// native -> Dart `linked`, `event` (payload).
final class BleLink: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
  static let shared = BleLink()

  private let service = CBUUID(string: "6F1D0001-6A4E-4C5A-9B1E-7472726E0001")
  private let eventId = CBUUID(string: "6F1D0002-6A4E-4C5A-9B1E-7472726E0001")
  private let commandId = CBUUID(string: "6F1D0003-6A4E-4C5A-9B1E-7472726E0001")
  private let pinKey = "trrn_ble_pin"
  private let peripheralKey = "trrn_ble_peripheral"

  private var central: CBCentralManager?
  private var peripheral: CBPeripheral?
  private var command: CBCharacteristic?
  private var channel: FlutterMethodChannel?
  private var tag: Data?

  func setUp() {
    if let pin = UserDefaults.standard.string(forKey: pinKey) { tag = BleLink.tag(pin) }
    central = CBCentralManager(delegate: self, queue: nil, options: [
      CBCentralManagerOptionRestoreIdentifierKey: "trrn-central",
      CBCentralManagerOptionShowPowerAlertKey: false,
    ])
  }

  func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "trrn/ble", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      switch call.method {
      case "start":
        let pin = (call.arguments as? [String: Any])?["pin"] as? String ?? ""
        if UserDefaults.standard.string(forKey: self.pinKey) != pin {
          // Paired again (new code): find the SIM phone afresh.
          UserDefaults.standard.removeObject(forKey: self.peripheralKey)
        }
        UserDefaults.standard.set(pin, forKey: self.pinKey)
        self.tag = BleLink.tag(pin)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        self.begin()
      case "stop":
        UserDefaults.standard.removeObject(forKey: self.pinKey)
        UserDefaults.standard.removeObject(forKey: self.peripheralKey)
        self.tag = nil
        if let p = self.peripheral { self.central?.cancelPeripheralConnection(p) }
        self.central?.stopScan()
        self.peripheral = nil
      default:
        return result(FlutterMethodNotImplemented)
      }
      result(nil)
    }
  }

  static func tag(_ pin: String) -> Data {
    Data(SHA256.hash(data: Data(pin.utf8)).prefix(4))
  }

  /// Connects to the known SIM phone and scans for it at the same time.
  ///
  /// Android advertises from a private address that changes every few
  /// minutes and whenever Trrn restarts its Bluetooth side, and iOS cannot
  /// tell that the new address is the same phone. A pending connect to the
  /// saved identifier can then wait forever, so the scan (which iOS keeps
  /// running in the background for a service UUID) finds the SIM phone at
  /// its new address and [didDiscover] switches to it.
  private func begin() {
    guard let central, central.state == .poweredOn, tag != nil else { return }
    if let peripheral, peripheral.state == .connected { return }
    if peripheral == nil,
       let saved = UserDefaults.standard.string(forKey: peripheralKey),
       let id = UUID(uuidString: saved),
       let known = central.retrievePeripherals(withIdentifiers: [id]).first {
      connect(known)
    }
    if !central.isScanning {
      print("[TrrnBle] scanning for the SIM phone")
      central.scanForPeripherals(withServices: [service], options: nil)
    }
  }

  private func connect(_ p: CBPeripheral) {
    peripheral = p
    p.delegate = self
    // A pending connect never times out: iOS completes it whenever the SIM
    // phone is in range, even while Trrn is suspended.
    central?.connect(p, options: nil)
  }

  /// Answer ("A") or end ("E") the call on the SIM phone over Bluetooth.
  func send(_ text: String) {
    guard let peripheral, let command, peripheral.state == .connected else { return }
    peripheral.writeValue(Data(text.utf8), for: command, type: .withoutResponse)
  }

  // MARK: CBCentralManagerDelegate

  func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
    let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
    print("[TrrnBle] restored by iOS with \(restored.count) peripheral(s)")
    if let p = restored.first {
      peripheral = p
      p.delegate = self
    }
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    print("[TrrnBle] bluetooth state \(central.state.rawValue)")
    guard central.state == .poweredOn else { return }
    if let p = peripheral, p.state == .connected {
      p.discoverServices([service])
    } else {
      begin()
    }
  }

  func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                      advertisementData: [String: Any], rssi: NSNumber) {
    let data = (advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data])?[service]
    // The code's tag is in the scan response, which a background scan may
    // not ask for: with no tag at all, the service UUID has to do.
    guard let tag, data == nil || data == tag else { return }
    if let peripheral, peripheral.identifier == p.identifier, peripheral.state != .disconnected { return }
    print("[TrrnBle] found the paired SIM phone (tag \(data == nil ? "absent" : "ok"))")
    if let old = peripheral, old.identifier != p.identifier {
      // A pending connect to the old address would never finish.
      central.cancelPeripheralConnection(old)
    }
    if data != nil { UserDefaults.standard.set(p.identifier.uuidString, forKey: peripheralKey) }
    connect(p)
  }

  func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
    print("[TrrnBle] connected")
    central.stopScan()
    if p.identifier != peripheral?.identifier { peripheral = p; p.delegate = self }
    UserDefaults.standard.set(p.identifier.uuidString, forKey: peripheralKey)
    p.discoverServices([service])
    channel?.invokeMethod("linked", arguments: nil)
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
    guard p.identifier == peripheral?.identifier, tag != nil else { return }
    connect(p)
    begin()
  }

  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
    // Our own cancel of a stale address: the new one is already connecting.
    guard p.identifier == peripheral?.identifier else { return }
    print("[TrrnBle] disconnected, waiting to reconnect")
    command = nil
    guard tag != nil else { return }
    // The same address may come back, or the SIM phone may return at a new one.
    connect(p)
    begin()
  }

  // MARK: CBPeripheralDelegate

  func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
    for s in p.services ?? [] where s.uuid == service {
      p.discoverCharacteristics([eventId, commandId], for: s)
    }
  }

  func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
    for c in s.characteristics ?? [] {
      if c.uuid == eventId { p.setNotifyValue(true, for: c) }
      if c.uuid == commandId { command = c }
    }
  }

  func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
    guard c.uuid == eventId, let value = c.value, let text = String(data: value, encoding: .utf8) else { return }
    print("[TrrnBle] event \(text.prefix(12))")
    let parts = text.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
    switch parts.first {
    case "1":
      CallKitController.shared.reportIncomingFromBle(number: parts.count > 1 ? parts[1] : "")
    case "2":
      let content = UNMutableNotificationContent()
      content.title = parts.count > 1 ? parts[1] : "رسالة"
      content.body = parts.count > 2 ? parts[2] : ""
      content.sound = .default
      UNUserNotificationCenter.current().add(
        UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    case "3":
      CallKitController.shared.endedFromBle()
    default:
      break
    }
    channel?.invokeMethod("event", arguments: text)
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

  var hasActiveCall: Bool { current != nil }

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
      case "setMuted":
        self.setMuted(args["on"] as? Bool ?? false)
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
    update.supportsHolding = true
    update.supportsGrouping = false
    update.supportsUngrouping = false
    update.supportsDTMF = true
    return update
  }

  /// Rings for a call the Bluetooth wake channel announced (Dart may not run yet).
  func reportIncomingFromBle(number: String) {
    reportIncoming(number: number, name: "") { _ in }
  }

  func endedFromBle() { hostEnded() }

  private func reportIncoming(number: String, name: String, result: @escaping FlutterResult) {
    if let uuid = current {
      // Already ringing (often from the Bluetooth wake, which knows no name
      // and may have come before the SIM phone knew the number): show the
      // caller's number and name now.
      if !outgoing, !number.isEmpty {
        provider.reportCall(with: uuid, updated: update(number: number, name: name))
      }
      return result(nil)
    }
    let uuid = UUID()
    current = uuid
    muted = false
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
    muted = false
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
    VoiceEngine.configureSession()
    provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    VoiceEngine.configureSession()
    connected = true
    channel?.invokeMethod("answer", arguments: nil)
    // Also over Bluetooth, in case the Wi-Fi link is not back yet.
    BleLink.shared.send("A")
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    if current == action.callUUID { current = nil }
    channel?.invokeMethod("end", arguments: nil)
    BleLink.shared.send("E")
    action.fulfill()
  }

  /// Mute as last told by Dart or the system screen, to avoid echoing it back.
  private var muted = false

  /// Mirrors Trrn's mute in the system call screen.
  private func setMuted(_ on: Bool) {
    guard let uuid = current, on != muted else { return }
    muted = on
    controller.request(CXTransaction(action: CXSetMutedCallAction(call: uuid, muted: on))) { _ in }
  }

  // Mute, hold and keypad from the system call screen act on the SIM phone's call.
  func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
    if action.isMuted != muted {
      muted = action.isMuted
      channel?.invokeMethod("mute", arguments: action.isMuted)
    }
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
    channel?.invokeMethod("hold", arguments: action.isOnHold)
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
    for digit in action.digits {
      channel?.invokeMethod("dtmf", arguments: String(digit))
    }
    action.fulfill()
  }

  func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    VoiceEngine.shared.sessionActivated()
  }

  func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
    VoiceEngine.shared.sessionDeactivated()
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
    registrar.register(GlassFactory(messenger: messenger, kind: .keypad), withId: "trrn/keypad")
    registrar.register(GlassFactory(messenger: messenger, kind: .contacts), withId: "trrn/contacts-list")
    registrar.register(GlassFactory(messenger: messenger, kind: .recents), withId: "trrn/recents")
    registrar.register(GlassFactory(messenger: messenger, kind: .messages), withId: "trrn/messages-list")
  }
}

final class GlassFactory: NSObject, FlutterPlatformViewFactory {
  enum Kind { case tabBar, button, keypad, contacts, recents, messages }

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
    case .tabBar:
      // iOS 26: the system tab bar, whose selection lens is Apple's own Liquid
      // Glass (swells under the finger, follows it, refracts the icons).
      if #available(iOS 26.0, *) {
        return SystemTabBarPlatformView(params: params, channel: channel)
      }
      return GlassTabBarPlatformView(params: params, channel: channel)
    case .button: return GlassButtonPlatformView(params: params, channel: channel)
    case .keypad: return KeypadPlatformView(params: params, channel: channel)
    case .contacts: return ContactsPlatformView(params: params, channel: channel)
    case .recents: return RecentsPlatformView(params: params, channel: channel)
    case .messages: return MessagesPlatformView(params: params, channel: channel)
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
    let next = params["selected"] as? Int ?? selected
    if next != selected {
      withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { selected = next }
    }
  }
}

struct GlassTabBar: View {
  @ObservedObject var model: TabBarModel
  let onSelect: (Int) -> Void

  /// Where the finger is while dragging the selection bubble, or nil.
  @State private var dragX: CGFloat?

  private let spring = Animation.spring(response: 0.35, dampingFraction: 0.8)

  var body: some View {
    GeometryReader { geo in
      let count = max(model.items.count, 1)
      let inner = geo.size.width - 16
      let itemWidth = inner / CGFloat(count)
      let selectedIndex = model.items.firstIndex { $0.id == model.selected } ?? 0
      let hovered = dragX.map { min(max(Int($0 / itemWidth), 0), count - 1) }
      ZStack(alignment: .leading) {
        // The Liquid Glass bubble behind the selected tab. It follows the
        // finger while dragged (slightly lifted) and snaps to a tab on release.
        Color.clear
          .modifier(GlassCapsule())
          .frame(width: itemWidth, height: geo.size.height - 12)
          .scaleEffect(dragX == nil ? 1 : 1.08)
          .offset(x: bubbleX(selectedIndex, itemWidth, inner))
          .animation(dragX == nil ? spring : .interactiveSpring(), value: dragX)
          .animation(spring, value: model.selected)

        HStack(spacing: 0) {
          ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
            Button {
              withAnimation(spring) { model.selected = item.id }
              onSelect(item.id)
            } label: {
              tabLabel(item, highlighted: (hovered ?? selectedIndex) == index)
                .frame(width: itemWidth)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
      }
      .padding(.horizontal, 8)
      .frame(width: geo.size.width, height: geo.size.height)
      .contentShape(Rectangle())
      // High priority so a horizontal drag wins over the tab buttons (a tap
      // still selects a tab), like the iOS 26 tab bar.
      .highPriorityGesture(
        DragGesture(minimumDistance: 4, coordinateSpace: .local)
          .onChanged { value in
            dragX = min(max(value.location.x - 8, itemWidth / 2), inner - itemWidth / 2)
          }
          .onEnded { value in
            let x = min(max(value.location.x - 8, 0), inner - 1)
            let index = min(max(Int(x / itemWidth), 0), count - 1)
            dragX = nil
            let id = model.items[index].id
            if id != model.selected {
              UIImpactFeedbackGenerator(style: .light).impactOccurred()
              withAnimation(spring) { model.selected = id }
              onSelect(id)
            }
          }
      )
    }
    .modifier(GlassCapsule())
    .padding(.horizontal, 2)
  }

  private func bubbleX(_ selected: Int, _ itemWidth: CGFloat, _ inner: CGFloat) -> CGFloat {
    if let dragX { return dragX - itemWidth / 2 }
    return CGFloat(selected) * itemWidth
  }

  private func tabLabel(_ item: TabBarModel.Item, highlighted: Bool) -> some View {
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
      Text(item.label).font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
    }
    .foregroundStyle(highlighted ? Color.accentColor : Color.primary)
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

/// The same regular Liquid Glass the system tab bar uses.
struct TabBarGlass: ViewModifier {
  func body(content: Content) -> some View {
    if #available(iOS 26.0, *) {
      content.glassEffect(.regular.interactive(), in: .circle)
    } else {
      content.background(.ultraThinMaterial, in: Circle())
    }
  }
}

/// The separated last tab (Messages): its own round glass button beside the
/// tab bar, like the iOS 26 Search tab.
final class SeparateTabModel: ObservableObject {
  @Published var symbol = "circle"
  @Published var label = ""
  @Published var badge = 0
  @Published var selected = false
}

struct SeparateTabButton: View {
  @ObservedObject var model: SeparateTabModel
  let onTap: () -> Void

  var body: some View {
    Button(action: onTap) {
      Image(systemName: model.symbol)
        .font(.system(size: 20, weight: .medium))
        .foregroundStyle(model.selected ? Color.accentColor : Color.primary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Circle())
        .overlay(alignment: .topTrailing) {
          if model.badge > 0 {
            Text("\(model.badge)")
              .font(.caption2.bold())
              .foregroundStyle(.white)
              .padding(.horizontal, 5)
              .background(Capsule().fill(.red))
              .offset(x: -8, y: 8)
          }
        }
    }
    .buttonStyle(.plain)
    .modifier(TabBarGlass())
    .accessibilityLabel(model.label)
  }
}

/// Lays out the system tab bar at its own height (stretching it squeezes the
/// tabs against the platter's edges) at the bottom, and the separate round
/// tab beside it with the same height and centre line as the bar's glass.
final class TabBarContainer: UIView {
  weak var bar: UITabBar?
  weak var separate: UIView?
  let gap: CGFloat = 10

  override func layoutSubviews() {
    super.layoutSubviews()
    guard let bar else { return }
    let rtl = semanticContentAttribute == .forceRightToLeft
    var barWidth = bounds.width
    if separate != nil { barWidth -= gap + 1 } // refined below
    // The bar's natural height for this width.
    var barHeight = bar.sizeThatFits(CGSize(width: barWidth, height: .greatestFiniteMagnitude)).height
    barHeight = min(max(barHeight, 44), bounds.height)
    var circle: CGFloat = 0
    if separate != nil {
      circle = barHeight
      barWidth = bounds.width - circle - gap
    }
    let barX = rtl ? bounds.width - barWidth : 0
    bar.frame = CGRect(x: barX, y: bounds.height - barHeight, width: barWidth, height: barHeight)
    bar.layoutIfNeeded()
    guard let separate else { return }
    // Match the glass platter the bar draws (it can be smaller than the bar).
    let platter = Self.platterFrame(in: bar).map { bar.convert($0, to: self) } ?? bar.frame
    let size = platter.height
    let x = rtl ? bar.frame.minX - gap - size : bar.frame.maxX + gap
    separate.frame = CGRect(x: x, y: platter.midY - size / 2, width: size, height: size)
  }

  /// The widest descendant of the bar shorter than the bar itself and at
  /// least 70% of its width: the glass platter behind the tabs.
  static func platterFrame(in bar: UITabBar) -> CGRect? {
    var best: CGRect?
    func walk(_ view: UIView) {
      for sub in view.subviews where !sub.isHidden {
        let f = sub.convert(sub.bounds, to: bar)
        if f.width >= bar.bounds.width * 0.7, f.height >= 40, f.height < bar.bounds.height - 0.5 {
          if best == nil || f.height > best!.height { best = f }
        }
        walk(sub)
      }
    }
    walk(bar)
    return best
  }
}

/// The real UITabBar for iOS 26, so the drag lens is the system's Liquid
/// Glass rather than a glass capsule drawn under the icons. With
/// `separateLast`, the last tab is a round glass button of its own.
@available(iOS 26.0, *)
final class SystemTabBarPlatformView: NSObject, FlutterPlatformView, UITabBarDelegate {
  private let container = TabBarContainer()
  private let bar = UITabBar()
  private let channel: FlutterMethodChannel
  private let separate = SeparateTabModel()
  private var separateHost: UIHostingController<SeparateTabButton>?
  private var separateTag = -1
  /// label|symbol of each item, to rebuild the items only when they change.
  private var signature: [String] = []

  init(params: [String: Any], channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    container.backgroundColor = .clear
    container.semanticContentAttribute = .forceRightToLeft
    bar.semanticContentAttribute = .forceRightToLeft
    bar.delegate = self
    container.addSubview(bar)
    container.bar = bar

    if params["separateLast"] as? Bool ?? false {
      let host = UIHostingController(
        rootView: SeparateTabButton(model: separate) { [weak self] in self?.selectSeparate() }
      )
      host.view.backgroundColor = .clear
      container.addSubview(host.view)
      container.separate = host.view
      separateHost = host
    }
    apply(params)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "update", let params = call.arguments as? [String: Any] {
        self?.apply(params)
      }
      result(nil)
    }
  }

  func view() -> UIView { container }

  private func apply(_ params: [String: Any]) {
    let raw = params["items"] as? [[String: Any]] ?? []
    // The last item goes to the separate button, the rest to the bar.
    let barCount = separateHost != nil ? max(raw.count - 1, 0) : raw.count
    let barItems = Array(raw.prefix(barCount))
    let next = raw.map { "\($0["label"] as? String ?? "")|\($0["symbol"] as? String ?? "")" }
    if next != signature {
      signature = next
      bar.setItems(
        barItems.enumerated().map { index, item in
          UITabBarItem(
            title: item["label"] as? String ?? "",
            image: UIImage(systemName: item["symbol"] as? String ?? "circle"),
            tag: index
          )
        },
        animated: false
      )
      if separateHost != nil, let last = raw.last {
        separateTag = raw.count - 1
        separate.symbol = last["symbol"] as? String ?? "circle"
        separate.label = last["label"] as? String ?? ""
      }
    }
    for (index, item) in (bar.items ?? []).enumerated() where index < barItems.count {
      let badge = barItems[index]["badge"] as? Int ?? 0
      item.badgeValue = badge > 0 ? "\(badge)" : nil
    }
    if separateHost != nil, let last = raw.last {
      separate.badge = last["badge"] as? Int ?? 0
    }
    let selected = params["selected"] as? Int ?? 0
    separate.selected = selected == separateTag
    if separate.selected {
      bar.selectedItem = nil
    } else if let item = bar.items?.first(where: { $0.tag == selected }), bar.selectedItem !== item {
      bar.selectedItem = item
    }
  }

  private func selectSeparate() {
    guard separateTag >= 0, !separate.selected else { return }
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    separate.selected = true
    bar.selectedItem = nil
    channel.invokeMethod("select", arguments: separateTag)
  }

  func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
    separate.selected = false
    channel.invokeMethod("select", arguments: item.tag)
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

// MARK: Keypad

final class KeypadModel: ObservableObject {
  @Published var number = ""
  @Published var enabled = true
  /// The last number called: the call button fills it in when nothing is typed.
  @Published var redial = ""
  /// The name for `redial` (the number itself when no contact has it).
  @Published var redialName = ""
  @Published var bottomInset: CGFloat = 0

  func update(_ params: [String: Any]) {
    enabled = params["enabled"] as? Bool ?? true
    redial = params["redial"] as? String ?? ""
    redialName = params["redialName"] as? String ?? ""
    bottomInset = CGFloat(params["bottomInset"] as? Double ?? 0)
  }
}

/// The Phone app's keypad: number on top, 3x4 round glass keys, green call button.
struct KeypadView: View {
  @ObservedObject var model: KeypadModel
  let onDial: (String) -> Void

  private let keys: [(String, String)] = [
    ("1", " "), ("2", "ABC"), ("3", "DEF"),
    ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
    ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"),
    ("*", " "), ("0", "+"), ("#", " "),
  ]
  private let size: CGFloat = 78

  /// The name under the number: only while it is the redialed one and a
  /// contact (or the call log) named it.
  private var shownName: String {
    guard !model.number.isEmpty, model.number == model.redial,
          model.redialName != model.redial else { return "" }
    return model.redialName
  }

  var body: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 8)
      Text(model.number.isEmpty ? " " : model.number)
        .font(.system(size: model.number.count > 12 ? 32 : 40, weight: .regular))
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .frame(height: 56)
      // The redialed number's name, like the Phone app.
      Text(shownName.isEmpty ? " " : shownName)
        .font(.system(size: 17, weight: .medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 24)
        .environment(\.layoutDirection, .rightToLeft)
      Spacer(minLength: 8)
      LazyVGrid(
        columns: Array(repeating: GridItem(.fixed(size), spacing: 24), count: 3),
        spacing: 16
      ) {
        ForEach(keys, id: \.0) { key in keyButton(key.0, key.1) }
      }
      HStack(spacing: 24) {
        Color.clear.frame(width: size, height: size)
        Button { call() } label: {
          Image(systemName: "phone.fill")
            .font(.system(size: 30, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .modifier(GlassShape(round: true, tint: .green))
        .disabled(!model.enabled || (model.number.isEmpty && model.redial.isEmpty))
        .opacity(model.enabled ? 1 : 0.45)
        Button { delete() } label: {
          Image(systemName: "delete.left.fill")
            .font(.system(size: 24))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(model.number.isEmpty ? 0 : 1)
        .disabled(model.number.isEmpty)
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in model.number = "" })
      }
      .padding(.top, 16)
      Spacer(minLength: 8)
      Color.clear.frame(height: model.bottomInset)
    }
    .environment(\.layoutDirection, .leftToRight)
  }

  private func keyButton(_ digit: String, _ letters: String) -> some View {
    VStack(spacing: -2) {
      Text(digit).font(.system(size: 34, weight: .regular))
      Text(letters).font(.system(size: 10, weight: .bold)).kerning(1.5)
        .foregroundStyle(.secondary)
    }
    .foregroundStyle(Color.primary)
    .frame(width: size, height: size)
    .contentShape(Circle())
    .modifier(GlassShape(round: true, tint: nil))
    .onTapGesture { press(digit) }
    .onLongPressGesture(minimumDuration: 0.5) {
      press(digit == "0" ? "+" : digit)
    }
  }

  private func press(_ text: String) {
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    model.number += text
  }

  private func delete() {
    if !model.number.isEmpty { model.number.removeLast() }
  }

  private func call() {
    guard model.enabled else { return }
    if model.number.isEmpty {
      // Like the iPhone: fill in the last number called; press again to call.
      guard !model.redial.isEmpty else { return }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      model.number = model.redial
      return
    }
    onDial(model.number)
  }
}

final class KeypadPlatformView: GlassHost<KeypadView> {
  private let model = KeypadModel()

  init(params: [String: Any], channel: FlutterMethodChannel) {
    model.update(params)
    let view = KeypadView(model: model) { number in
      channel.invokeMethod("dial", arguments: number)
    }
    super.init(view)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "update", let params = call.arguments as? [String: Any] {
        self?.model.update(params)
      }
      result(nil)
    }
  }
}

// MARK: Contacts list

final class ContactsModel: ObservableObject {
  struct Entry: Identifiable {
    let id: Int
    let name: String
    let numbers: [String]
  }

  @Published var entries: [Entry] = []
  @Published var enabled = true
  @Published var bottomInset: CGFloat = 0

  func update(_ params: [String: Any]) {
    let raw = params["contacts"] as? [[String: Any]] ?? []
    entries = raw.enumerated().map { index, item in
      Entry(id: index, name: item["name"] as? String ?? "", numbers: item["numbers"] as? [String] ?? [])
    }
    enabled = params["enabled"] as? Bool ?? true
    bottomInset = CGFloat(params["bottomInset"] as? Double ?? 0)
  }
}

/// A searchable contacts list with letter sections; tapping a contact offers its numbers.
struct ContactsListView: View {
  @ObservedObject var model: ContactsModel
  let onDial: (String) -> Void

  @State private var query = ""
  @State private var picked: ContactsModel.Entry?

  private var sections: [(String, [ContactsModel.Entry])] {
    let q = query.trimmingCharacters(in: .whitespaces)
    let digits = q.filter(\.isNumber)
    let filtered = q.isEmpty ? model.entries : model.entries.filter { entry in
      entry.name.localizedCaseInsensitiveContains(q)
        || (!digits.isEmpty && entry.numbers.contains { $0.filter(\.isNumber).contains(digits) })
    }
    let groups = Dictionary(grouping: filtered) { entry -> String in
      guard let first = entry.name.first else { return "#" }
      return first.isLetter ? String(first).uppercased() : "#"
    }
    return groups.keys
      .sorted { a, b in
        if a == "#" { return false }
        if b == "#" { return true }
        return a.localizedStandardCompare(b) == .orderedAscending
      }
      .map { key in (key, groups[key]!.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("بحث", text: $query)
          .textFieldStyle(.plain)
          .autocorrectionDisabled()
          .submitLabel(.search)
          .onSubmit { hideKeyboard() }
        if !query.isEmpty {
          Button { query = "" } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 12)
      .frame(height: 40)
      .modifier(GlassCapsule())
      .padding(.horizontal, 16)
      .padding(.vertical, 8)

      if model.entries.isEmpty {
        Spacer()
        Text("مفيش أسماء لسه").foregroundStyle(.secondary)
        Spacer()
      } else {
        List {
          ForEach(sections, id: \.0) { section in
            Section(header: Text(section.0)) {
              ForEach(section.1) { entry in
                Button {
                  hideKeyboard()
                  picked = entry
                } label: {
                  Text(entry.name).foregroundStyle(Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .listRowBackground(Color.clear)
                // Attached to the row so the number picker opens from the
                // tapped contact, not from the screen's top or bottom edge.
                .confirmationDialog(
                  entry.name,
                  isPresented: Binding(
                    get: { picked?.id == entry.id },
                    set: { if !$0, picked?.id == entry.id { picked = nil } }
                  ),
                  titleVisibility: .visible
                ) {
                  ForEach(entry.numbers, id: \.self) { number in
                    Button("اتصل بـ \(number)") { onDial(number) }
                      .disabled(!model.enabled)
                  }
                  Button("إلغاء", role: .cancel) {}
                }
              }
            }
          }
          Color.clear.frame(height: model.bottomInset).listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .modifier(ClearListBackground())
        .simultaneousGesture(DragGesture().onChanged { _ in hideKeyboard() })
      }
    }
    .environment(\.layoutDirection, .rightToLeft)
  }
}

struct ClearListBackground: ViewModifier {
  func body(content: Content) -> some View {
    if #available(iOS 16.0, *) {
      content.scrollContentBackground(.hidden).scrollDismissesKeyboard(.immediately)
    } else {
      content
    }
  }
}

final class ContactsPlatformView: GlassHost<ContactsListView> {
  private let model = ContactsModel()

  init(params: [String: Any], channel: FlutterMethodChannel) {
    model.update(params)
    let view = ContactsListView(model: model) { number in
      channel.invokeMethod("dial", arguments: number)
    }
    super.init(view)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "update", let params = call.arguments as? [String: Any] {
        self?.model.update(params)
      }
      result(nil)
    }
  }
}

// MARK: Recents

final class RecentsModel: ObservableObject {
  struct Call: Hashable {
    let type: String
    let date: Date
    let duration: Int
  }

  struct Row: Identifiable {
    let id: Int
    let ids: [Int]
    let name: String
    let number: String
    let subtitle: String
    let sim: String
    let missed: Bool
    let type: String
    let date: Date
    let calls: [Call]
  }

  @Published var rows: [Row] = []
  @Published var enabled = true
  @Published var bottomInset: CGFloat = 0

  func update(_ params: [String: Any]) {
    let raw = params["groups"] as? [[String: Any]] ?? []
    rows = raw.map { g in
      let ids = (g["ids"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue }
      let calls = (g["calls"] as? [[String: Any]] ?? []).map { c in
        Call(
          type: c["type"] as? String ?? "",
          date: Date(timeIntervalSince1970: ((c["ts"] as? NSNumber)?.doubleValue ?? 0) / 1000),
          duration: (c["duration"] as? NSNumber)?.intValue ?? 0
        )
      }
      return Row(
        id: ids.first ?? 0,
        ids: ids,
        name: g["name"] as? String ?? "",
        number: g["number"] as? String ?? "",
        subtitle: g["subtitle"] as? String ?? "",
        sim: g["sim"] as? String ?? "",
        missed: g["missed"] as? Bool ?? false,
        type: g["type"] as? String ?? "",
        date: calls.first?.date ?? Date(),
        calls: calls
      )
    }
    enabled = params["enabled"] as? Bool ?? true
    bottomInset = CGFloat(params["bottomInset"] as? Double ?? 0)
  }
}

/// The Phone app's Recents: All / Missed, rows with the call type, a
/// relative date and an info button. Tap calls back; swipe hides the row here.
struct RecentsView: View {
  @ObservedObject var model: RecentsModel
  let onDial: (String) -> Void
  let onHide: ([Int]) -> Void

  @State private var missedOnly = false
  @State private var info: RecentsModel.Row?

  private var rows: [RecentsModel.Row] {
    missedOnly ? model.rows.filter(\.missed) : model.rows
  }

  var body: some View {
    VStack(spacing: 0) {
      Picker("", selection: $missedOnly) {
        Text("الكل").tag(false)
        Text("الفايتة").tag(true)
      }
      .pickerStyle(.segmented)
      .padding(.horizontal, 16)
      .padding(.vertical, 8)

      if rows.isEmpty {
        Spacer()
        Text(missedOnly ? "مفيش مكالمات فايتة" : "مفيش مكالمات لسه").foregroundStyle(.secondary)
        Spacer()
      } else {
        List {
          ForEach(rows) { row in
            rowView(row)
              .listRowBackground(Color.clear)
              .swipeActions(edge: .trailing) {
                Button(role: .destructive) { onHide(row.ids) } label: {
                  Label("مسح", systemImage: "trash")
                }
              }
          }
          Color.clear.frame(height: model.bottomInset).listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .modifier(ClearListBackground())
      }
    }
    .environment(\.layoutDirection, .rightToLeft)
    .sheet(item: $info) { row in RecentInfoView(row: row, enabled: model.enabled, onDial: onDial) }
  }

  private func rowView(_ row: RecentsModel.Row) -> some View {
    HStack(spacing: 10) {
      Image(systemName: Self.icon(row.type))
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.secondary)
        .frame(width: 18)
      VStack(alignment: .leading, spacing: 2) {
        Text(row.calls.count > 1 ? "\(row.name) (\(row.calls.count))" : row.name)
          .font(.body.weight(.semibold))
          .foregroundStyle(row.missed ? Color.red : Color.primary)
          .lineLimit(1)
        HStack(spacing: 4) {
          if !row.sim.isEmpty { SimBadge(text: row.sim) }
          Text(row.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }
      }
      Spacer(minLength: 4)
      Text(Self.relative(row.date)).font(.subheadline).foregroundStyle(.secondary)
      Button { info = row } label: {
        Image(systemName: "info.circle").font(.system(size: 20)).foregroundStyle(Color.accentColor)
      }
      .buttonStyle(.borderless)
    }
    .contentShape(Rectangle())
    .onTapGesture {
      if model.enabled { onDial(row.number) }
    }
  }

  static func icon(_ type: String) -> String {
    switch type {
    case "outgoing": return "phone.arrow.up.right.fill"
    case "missed": return "phone.arrow.down.left.fill"
    case "rejected": return "phone.down.fill"
    default: return "phone.arrow.down.left.fill"
    }
  }

  static func label(_ type: String) -> String {
    switch type {
    case "outgoing": return "مكالمة صادرة"
    case "missed": return "مكالمة فايتة"
    case "rejected": return "مكالمة مرفوضة"
    default: return "مكالمة واردة"
    }
  }

  /// Time today, "امبارح", the weekday within a week, else the date.
  static func relative(_ date: Date) -> String {
    let cal = Calendar.current
    let f = DateFormatter()
    f.locale = Locale(identifier: "ar")
    if cal.isDateInToday(date) {
      f.timeStyle = .short
      return f.string(from: date)
    }
    if cal.isDateInYesterday(date) { return "امبارح" }
    if let days = cal.dateComponents([.day], from: date, to: Date()).day, days < 7 {
      f.dateFormat = "EEEE"
      return f.string(from: date)
    }
    f.dateStyle = .short
    return f.string(from: date)
  }
}

/// Details of one Recents row: its calls with time and duration, and a call button.
struct RecentInfoView: View {
  let row: RecentsModel.Row
  let enabled: Bool
  let onDial: (String) -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(spacing: 12) {
      Capsule().fill(.secondary.opacity(0.4)).frame(width: 36, height: 5).padding(.top, 8)
      Text(row.name).font(.title2.bold()).lineLimit(1).padding(.top, 8)
      if row.name != row.number {
        Text(row.number).foregroundStyle(.secondary).environment(\.layoutDirection, .leftToRight)
      }
      Button {
        dismiss()
        onDial(row.number)
      } label: {
        Label("اتصال", systemImage: "phone.fill")
          .font(.body.weight(.semibold))
          .foregroundStyle(.white)
          .frame(maxWidth: .infinity, minHeight: 50)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .modifier(GlassShape(round: false, tint: .green))
      .disabled(!enabled)
      .opacity(enabled ? 1 : 0.45)
      .padding(.horizontal, 24)
      List {
        ForEach(Array(row.calls.enumerated()), id: \.offset) { _, call in
          HStack {
            Image(systemName: RecentsView.icon(call.type)).foregroundStyle(.secondary)
            VStack(alignment: .leading) {
              Text(RecentsView.label(call.type))
                .foregroundStyle(call.type == "missed" ? Color.red : Color.primary)
              Text(Self.when(call.date)).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if call.duration > 0 {
              Text(Self.duration(call.duration)).font(.subheadline).foregroundStyle(.secondary)
            }
          }
        }
      }
      .listStyle(.insetGrouped)
    }
    .environment(\.layoutDirection, .rightToLeft)
    .presentationDetentsIfAvailable()
  }

  static func when(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "ar")
    f.dateStyle = .medium
    f.timeStyle = .short
    return f.string(from: date)
  }

  static func duration(_ seconds: Int) -> String {
    seconds >= 3600
      ? String(format: "%d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
      : String(format: "%d:%02d", seconds / 60, seconds % 60)
  }
}

extension View {
  @ViewBuilder func presentationDetentsIfAvailable() -> some View {
    if #available(iOS 16.0, *) {
      presentationDetents([.medium, .large])
    } else {
      self
    }
  }
}

final class RecentsPlatformView: GlassHost<RecentsView> {
  private let model = RecentsModel()

  init(params: [String: Any], channel: FlutterMethodChannel) {
    model.update(params)
    let view = RecentsView(
      model: model,
      onDial: { number in channel.invokeMethod("dial", arguments: number) },
      onHide: { ids in channel.invokeMethod("hide", arguments: ids) }
    )
    super.init(view)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "update", let params = call.arguments as? [String: Any] {
        self?.model.update(params)
      }
      result(nil)
    }
  }
}

// MARK: SIMs

/// The small "1" / "2" SIM badge iOS shows on a dual-SIM iPhone.
struct SimBadge: View {
  let text: String

  var body: some View {
    Text(text)
      .font(.system(size: 10, weight: .bold))
      .foregroundStyle(.secondary)
      .frame(minWidth: 14, minHeight: 14)
      .overlay(RoundedRectangle(cornerRadius: 3).stroke(.secondary, lineWidth: 1))
  }
}

final class SimSettingsModel: ObservableObject {
  struct Sim: Identifiable {
    let id: Int
    let slot: Int
    let label: String
    let number: String
  }

  @Published var sims: [Sim] = []
  @Published var relayCalls: [Int: Bool] = [:]
  @Published var relaySms: [Int: Bool] = [:]
  @Published var callSim = 0
  @Published var smsSim = 0

  var onChange: (([String: Any]) -> Void)?

  func load(_ args: [String: Any]) {
    sims = (args["sims"] as? [[String: Any]] ?? []).map { s in
      let slot = (s["slot"] as? NSNumber)?.intValue ?? 0
      let name = (s["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (s["carrier"] as? String ?? "")
      return Sim(
        id: (s["subId"] as? NSNumber)?.intValue ?? -1,
        slot: slot,
        label: name.isEmpty ? "الخط \(slot + 1)" : "الخط \(slot + 1) · \(name)",
        number: s["number"] as? String ?? ""
      )
    }
    let settings = args["settings"] as? [String: Any] ?? [:]
    func flags(_ key: String) -> [Int: Bool] {
      var out: [Int: Bool] = [:]
      for (k, v) in settings[key] as? [String: Any] ?? [:] {
        if let id = Int(k) { out[id] = (v as? Bool) ?? true }
      }
      return out
    }
    relayCalls = flags("relayCalls")
    relaySms = flags("relaySms")
    callSim = (settings["callSim"] as? NSNumber)?.intValue ?? 0
    smsSim = (settings["smsSim"] as? NSNumber)?.intValue ?? 0
  }

  func binding(_ map: ReferenceWritableKeyPath<SimSettingsModel, [Int: Bool]>, _ id: Int) -> Binding<Bool> {
    Binding(
      get: { self[keyPath: map][id] ?? true },
      set: { self[keyPath: map][id] = $0; self.changed() }
    )
  }

  func choice(_ key: ReferenceWritableKeyPath<SimSettingsModel, Int>) -> Binding<Int> {
    Binding(
      get: { self[keyPath: key] },
      set: { self[keyPath: key] = $0; self.changed() }
    )
  }

  private func changed() {
    onChange?([
      "relayCalls": Dictionary(uniqueKeysWithValues: relayCalls.map { ("\($0.key)", $0.value) }),
      "relaySms": Dictionary(uniqueKeysWithValues: relaySms.map { ("\($0.key)", $0.value) }),
      "callSim": callSim,
      "smsSim": smsSim,
    ])
  }
}

/// "الخطوط": a grouped settings list, like the iPhone's Cellular settings.
struct SimSettingsView: View {
  @ObservedObject var model: SimSettingsModel
  let onDone: () -> Void

  var body: some View {
    NavigationView {
      Form {
        if model.sims.isEmpty {
          Text("تليفون الخط مبعتش خطوطه لسه").foregroundStyle(.secondary)
        }
        ForEach(model.sims) { sim in
          Section {
            Toggle("المكالمات توصل هنا", isOn: model.binding(\.relayCalls, sim.id))
            Toggle("الرسايل توصل هنا", isOn: model.binding(\.relaySms, sim.id))
          } header: {
            HStack(spacing: 6) {
              SimBadge(text: "\(sim.slot + 1)")
              Text(sim.label)
            }
          } footer: {
            if !sim.number.isEmpty {
              Text(sim.number).environment(\.layoutDirection, .leftToRight)
            }
          }
        }
        if !model.sims.isEmpty {
          Section {
            Picker("المكالمات الجديدة من", selection: model.choice(\.callSim)) { choices }
            Picker("الرسايل الجديدة من", selection: model.choice(\.smsSim)) { choices }
          } footer: {
            Text("لو اخترت \"اسأل كل مرة\" الآيفون هيسألك من أنهي خط قبل كل مكالمة أو رسالة.")
          }
        }
      }
      .navigationTitle("الخطوط")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("تم", action: onDone)
        }
      }
    }
    .environment(\.layoutDirection, .rightToLeft)
  }

  @ViewBuilder private var choices: some View {
    Text("الافتراضي").tag(0)
    if model.sims.count > 1 { Text("اسأل كل مرة").tag(-1) }
    ForEach(model.sims) { sim in Text(sim.label).tag(sim.id) }
  }
}

/// "trrn/sims" `show {sims, settings}` presents [SimSettingsView]; each change
/// is sent back as `changed {settings}`.
enum SimSettingsBridge {
  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "trrn/sims", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "show" else { return result(FlutterMethodNotImplemented) }
      let model = SimSettingsModel()
      model.load(call.arguments as? [String: Any] ?? [:])
      model.onChange = { settings in channel.invokeMethod("changed", arguments: settings) }
      var host: UIViewController?
      let view = SimSettingsView(model: model) { host?.dismiss(animated: true) }
      let controller = UIHostingController(rootView: view)
      host = controller
      guard let root = topController() else { return result(nil) }
      root.present(controller, animated: true)
      result(nil)
    }
  }

  static func topController() -> UIViewController? {
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
    while let presented = top?.presentedViewController { top = presented }
    return top
  }
}

// MARK: Messages list

final class MessagesListModel: ObservableObject {
  struct Row: Identifiable {
    let id: Int
    let address: String
    let name: String
    let initials: String
    let preview: String
    let date: Date
    let unread: Bool
    let sim: String
  }

  @Published var rows: [Row] = []
  @Published var bottomInset: CGFloat = 0

  func update(_ params: [String: Any]) {
    rows = (params["threads"] as? [[String: Any]] ?? []).map { t in
      Row(
        id: (t["threadId"] as? NSNumber)?.intValue ?? -1,
        address: t["address"] as? String ?? "",
        name: t["name"] as? String ?? "",
        initials: t["initials"] as? String ?? "",
        preview: t["preview"] as? String ?? "",
        date: Date(timeIntervalSince1970: ((t["ts"] as? NSNumber)?.doubleValue ?? 0) / 1000),
        unread: t["unread"] as? Bool ?? false,
        sim: t["sim"] as? String ?? ""
      )
    }
    bottomInset = CGFloat(params["bottomInset"] as? Double ?? 0)
  }
}

struct Avatar: View {
  let initials: String
  var size: CGFloat = 44

  var body: some View {
    ZStack {
      Circle().fill(LinearGradient(
        colors: [Color(white: 0.62), Color(white: 0.45)],
        startPoint: .top, endPoint: .bottom))
      if initials.isEmpty {
        Image(systemName: "person.fill")
          .font(.system(size: size * 0.5))
          .foregroundStyle(.white)
      } else {
        Text(initials)
          .font(.system(size: size * 0.4, weight: .semibold))
          .foregroundStyle(.white)
      }
    }
    .frame(width: size, height: size)
  }
}

/// The Messages app's conversation list: large title, compose button,
/// search, rows with avatar, preview, time and an unread dot.
struct MessagesListView: View {
  @ObservedObject var model: MessagesListModel
  let send: (String, Any?) -> Void
  @State private var query = ""

  private var rows: [MessagesListModel.Row] {
    let q = query.trimmingCharacters(in: .whitespaces)
    if q.isEmpty { return model.rows }
    let digits = q.filter(\.isNumber)
    return model.rows.filter {
      $0.name.localizedCaseInsensitiveContains(q)
        || $0.preview.localizedCaseInsensitiveContains(q)
        || (!digits.isEmpty && $0.address.filter(\.isNumber).contains(digits))
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("الرسايل").font(.largeTitle.bold())
        Spacer()
        Button { send("compose", nil) } label: {
          Image(systemName: "square.and.pencil")
            .font(.system(size: 20, weight: .medium))
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .modifier(GlassShape(round: true, tint: nil))
      }
      .padding(.horizontal, 16)
      .padding(.top, 4)

      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("بحث", text: $query)
          .textFieldStyle(.plain)
          .autocorrectionDisabled()
          .submitLabel(.search)
          .onSubmit { hideKeyboard() }
        if !query.isEmpty {
          Button { query = "" } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 12)
      .frame(height: 40)
      .modifier(GlassCapsule())
      .padding(.horizontal, 16)
      .padding(.vertical, 8)

      if rows.isEmpty {
        Spacer()
        Text(query.isEmpty ? "مفيش رسايل لسه" : "مفيش نتايج").foregroundStyle(.secondary)
        Spacer()
      } else {
        List {
          ForEach(rows) { row in
            rowView(row)
              .listRowBackground(Color.clear)
              .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 16))
              .swipeActions(edge: .leading) {
                if row.unread {
                  Button { send("markRead", row.id) } label: {
                    Label("مقروءة", systemImage: "message")
                  }
                  .tint(.blue)
                }
              }
              .swipeActions(edge: .trailing) {
                Button(role: .destructive) { send("hide", row.id) } label: {
                  Label("إخفاء", systemImage: "eye.slash")
                }
              }
          }
          Color.clear.frame(height: model.bottomInset).listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .modifier(ClearListBackground())
        .simultaneousGesture(DragGesture().onChanged { _ in hideKeyboard() })
      }
    }
    .environment(\.layoutDirection, .rightToLeft)
  }

  private func rowView(_ row: MessagesListModel.Row) -> some View {
    HStack(spacing: 10) {
      Circle()
        .fill(row.unread ? Color.blue : Color.clear)
        .frame(width: 10, height: 10)
      Avatar(initials: row.initials)
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(row.name).font(.body.weight(.semibold)).lineLimit(1)
          if !row.sim.isEmpty { SimBadge(text: row.sim) }
          Spacer(minLength: 4)
          Text(RecentsView.relative(row.date)).font(.subheadline).foregroundStyle(.secondary)
          Image(systemName: "chevron.left").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        Text(row.preview)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
    }
    .contentShape(Rectangle())
    .onTapGesture {
      hideKeyboard()
      send("open", ["threadId": row.id, "address": row.address])
    }
  }
}

final class MessagesPlatformView: GlassHost<MessagesListView> {
  private let model = MessagesListModel()

  init(params: [String: Any], channel: FlutterMethodChannel) {
    model.update(params)
    let view = MessagesListView(model: model) { method, args in
      channel.invokeMethod(method, arguments: args)
    }
    super.init(view)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "update", let params = call.arguments as? [String: Any] {
        self?.model.update(params)
      }
      result(nil)
    }
  }
}

// MARK: Chat

final class ChatModel: ObservableObject {
  struct Message: Identifiable {
    let id: String
    let body: String
    let date: Date
    let outgoing: Bool
    let status: String
    let ref: String
    let otp: String
    let error: String
  }

  struct Sim: Identifiable {
    let id: Int
    let label: String
    let badge: String
  }

  struct Suggestion: Identifiable {
    let id: String
    let name: String
    let number: String
  }

  @Published var address = ""
  @Published var name = ""
  @Published var initials = ""
  @Published var messages: [Message] = []
  @Published var more = false
  @Published var canSend = true
  @Published var sims: [Sim] = []
  @Published var askSim = false
  @Published var subId: Int? = nil
  @Published var composing = false
  @Published var contacts: [(name: String, numbers: [String])] = []

  func update(_ p: [String: Any]) {
    if let v = p["address"] as? String { address = v }
    if let v = p["name"] as? String { name = v }
    if let v = p["initials"] as? String { initials = v }
    if let list = p["messages"] as? [[String: Any]] {
      messages = list.map { m in
        Message(
          id: m["key"] as? String ?? UUID().uuidString,
          body: m["body"] as? String ?? "",
          date: Date(timeIntervalSince1970: ((m["ts"] as? NSNumber)?.doubleValue ?? 0) / 1000),
          outgoing: m["outgoing"] as? Bool ?? false,
          status: m["status"] as? String ?? "sent",
          ref: m["ref"] as? String ?? "",
          otp: m["otp"] as? String ?? "",
          error: m["error"] as? String ?? ""
        )
      }
    }
    if let v = p["more"] as? Bool { more = v }
    if let v = p["canSend"] as? Bool { canSend = v }
    if let v = p["askSim"] as? Bool { askSim = v }
    if let list = p["sims"] as? [[String: Any]] {
      sims = list.map {
        Sim(id: ($0["subId"] as? NSNumber)?.intValue ?? -1,
            label: $0["label"] as? String ?? "",
            badge: $0["badge"] as? String ?? "")
      }
    }
    if let list = p["contacts"] as? [[String: Any]] {
      contacts = list.map { ($0["name"] as? String ?? "", $0["numbers"] as? [String] ?? []) }
    }
  }

  func suggestions(for query: String) -> [Suggestion] {
    let q = query.trimmingCharacters(in: .whitespaces)
    if q.isEmpty { return [] }
    let digits = q.filter(\.isNumber)
    var out: [Suggestion] = []
    for c in contacts {
      let nameHit = c.name.localizedCaseInsensitiveContains(q)
      for n in c.numbers where nameHit || (!digits.isEmpty && n.filter(\.isNumber).contains(digits)) {
        out.append(Suggestion(id: c.name + n, name: c.name, number: n))
      }
      if out.count >= 40 { break }
    }
    return out
  }
}

/// A Messages-style conversation: bubbles grouped by day, delivery status
/// with retry, OTP copy chips, a growing text field and a send button. With
/// `composing` it starts with a "إلى:" field and contact suggestions.
struct ChatView: View {
  @ObservedObject var model: ChatModel
  let send: (String, Any?) -> Void
  let close: () -> Void

  @State private var text = ""
  @State private var to = ""
  @State private var pickingSim = false
  @State private var copied = ""

  var body: some View {
    VStack(spacing: 0) {
      header
      if model.composing && model.address.isEmpty {
        recipientField
        suggestions
      } else {
        thread
      }
      inputBar
    }
    .background(Color(uiColor: .systemBackground).ignoresSafeArea())
    .environment(\.layoutDirection, .rightToLeft)
    .confirmationDialog("تبعت من أنهي خط؟", isPresented: $pickingSim, titleVisibility: .visible) {
      ForEach(model.sims) { sim in
        Button(sim.label) { reallySend(subId: sim.id) }
      }
      Button("إلغاء", role: .cancel) {}
    }
  }

  private var header: some View {
    ZStack {
      VStack(spacing: 2) {
        if model.composing && model.address.isEmpty {
          Text("رسالة جديدة").font(.headline)
        } else {
          Avatar(initials: model.initials, size: 40)
          HStack(spacing: 4) {
            Text(model.name.isEmpty ? model.address : model.name)
              .font(.caption.weight(.semibold))
              .lineLimit(1)
            if let sim = model.sims.first(where: { $0.id == model.subId }), model.sims.count > 1 {
              SimBadge(text: sim.badge)
            }
          }
        }
      }
      HStack {
        Button(action: close) {
          Image(systemName: "chevron.right")
            .font(.system(size: 18, weight: .semibold))
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .modifier(GlassShape(round: true, tint: nil))
        Spacer()
        if model.sims.count > 1 && !(model.composing && model.address.isEmpty) {
          Menu {
            ForEach(model.sims) { sim in
              Button {
                model.subId = sim.id
              } label: {
                if model.subId == sim.id {
                  Label(sim.label, systemImage: "checkmark")
                } else {
                  Text(sim.label)
                }
              }
            }
          } label: {
            Image(systemName: "simcard.2")
              .font(.system(size: 18))
              .frame(width: 44, height: 44)
              .contentShape(Circle())
          }
          .modifier(GlassShape(round: true, tint: nil))
        }
      }
      .padding(.horizontal, 12)
    }
    .padding(.vertical, 6)
  }

  private var recipientField: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Text("إلى:").foregroundStyle(.secondary)
        TextField("اسم أو رقم", text: $to)
          .textFieldStyle(.plain)
          .keyboardType(.default)
          .autocorrectionDisabled()
          .submitLabel(.next)
          .onSubmit { useTyped() }
      }
      .padding(.horizontal, 16)
      .frame(height: 44)
      Divider()
    }
  }

  private var suggestions: some View {
    List {
      let typed = to.filter { $0.isNumber || $0 == "+" }
      if typed.count >= 3 {
        Button { useTyped() } label: {
          Label("إلى \(typed)", systemImage: "arrow.up.message")
            .foregroundStyle(Color.accentColor)
        }
        .listRowBackground(Color.clear)
      }
      ForEach(model.suggestions(for: to)) { s in
        Button { choose(s.number, name: s.name) } label: {
          VStack(alignment: .leading, spacing: 2) {
            Text(s.name).foregroundStyle(Color.primary)
            Text(s.number).font(.subheadline).foregroundStyle(.secondary)
              .environment(\.layoutDirection, .leftToRight)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .listRowBackground(Color.clear)
      }
    }
    .listStyle(.plain)
    .modifier(ClearListBackground())
  }

  private func useTyped() {
    let typed = to.filter { $0.isNumber || $0 == "+" }
    if typed.count >= 3 { choose(typed, name: "") }
  }

  private func choose(_ number: String, name: String) {
    model.address = number
    model.name = name
    send("select", number)
  }

  private var thread: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 4) {
          if model.more {
            Button("رسايل أقدم") { send("loadMore", nil) }
              .font(.footnote)
              .padding(.vertical, 8)
          }
          ForEach(Array(model.messages.enumerated()), id: \.element.id) { index, m in
            if index == 0 || !Calendar.current.isDate(m.date, inSameDayAs: model.messages[index - 1].date) {
              Text(Self.day(m.date))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 12)
                .padding(.bottom, 4)
            }
            bubble(m, last: index == model.messages.count - 1)
          }
          Color.clear.frame(height: 4).id("bottom")
        }
        .padding(.horizontal, 12)
      }
      // Sent on the right, received on the left, like Messages on an
      // English iPhone; each bubble's text keeps its own direction.
      .environment(\.layoutDirection, .leftToRight)
      .modifier(DismissKeyboardOnScroll())
      .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
      .onChange(of: model.messages.count) { _ in
        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
      }
    }
  }

  private func bubble(_ m: ChatModel.Message, last: Bool) -> some View {
    VStack(alignment: m.outgoing ? .trailing : .leading, spacing: 3) {
      Text(m.body)
        .multilineTextAlignment(Self.isRTL(m.body) ? .trailing : .leading)
        .environment(\.layoutDirection, Self.isRTL(m.body) ? .rightToLeft : .leftToRight)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .foregroundStyle(m.outgoing ? Color.white : Color.primary)
        .background(
          RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(m.outgoing ? Color.green : Color(uiColor: .systemGray5))
        )
        .contextMenu {
          Button { UIPasteboard.general.string = m.body } label: {
            Label("نسخ", systemImage: "doc.on.doc")
          }
          if !m.otp.isEmpty {
            Button { copy(m.otp) } label: {
              Label("نسخ الكود", systemImage: "number")
            }
          }
        }
      if !m.otp.isEmpty && !m.outgoing {
        Button { copy(m.otp) } label: {
          Label(copied == m.otp ? "اتنسخ" : "نسخ الكود \(m.otp)",
                systemImage: copied == m.otp ? "checkmark" : "doc.on.doc")
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .modifier(GlassCapsule())
      }
      if m.outgoing && m.status == "failed" {
        Button { send("retry", m.id) } label: {
          Label(
            m.error.isEmpty ? "ما اتبعتتش · ابعت تاني" : "ما اتبعتتش (\(m.error)) · ابعت تاني",
            systemImage: "exclamationmark.circle.fill"
          )
          .font(.caption)
          .foregroundStyle(.red)
          .environment(\.layoutDirection, .rightToLeft)
        }
        .buttonStyle(.plain)
      } else if m.outgoing && (last || m.status == "sending") {
        Text(m.status == "sending" ? "بتتبعت..." : "اتبعتت")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: m.outgoing ? .trailing : .leading)
    .padding(m.outgoing ? .leading : .trailing, 48)
  }

  /// Whether a message starts in a right-to-left script (Arabic).
  static func isRTL(_ text: String) -> Bool {
    for scalar in text.unicodeScalars {
      if CharacterSet.letters.contains(scalar) {
        return (0x0590...0x08FF).contains(scalar.value) || (0xFB1D...0xFEFF).contains(scalar.value)
      }
    }
    return false
  }

  private var inputBar: some View {
    HStack(alignment: .bottom, spacing: 8) {
      GrowingField(text: $text)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .modifier(GlassCapsule())
      Button { trySend() } label: {
        Image(systemName: "arrow.up")
          .font(.system(size: 17, weight: .bold))
          .foregroundStyle(.white)
          .frame(width: 36, height: 36)
          .background(Circle().fill(canSendNow ? Color.green : Color.gray.opacity(0.5)))
      }
      .buttonStyle(.plain)
      .disabled(!canSendNow)
      .padding(.bottom, 2)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
  }

  private var canSendNow: Bool {
    model.canSend && !model.address.isEmpty
      && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private func trySend() {
    guard canSendNow else { return }
    if model.subId == nil && model.askSim && model.sims.count > 1 {
      pickingSim = true
    } else {
      reallySend(subId: model.subId)
    }
  }

  private func reallySend(subId: Int?) {
    var args: [String: Any] = ["address": model.address, "body": text]
    if let subId { args["subId"] = subId }
    send("send", args)
    text = ""
  }

  private func copy(_ code: String) {
    UIPasteboard.general.string = code
    UINotificationFeedbackGenerator().notificationOccurred(.success)
    copied = code
  }

  static func day(_ date: Date) -> String {
    let cal = Calendar.current
    let f = DateFormatter()
    f.locale = Locale(identifier: "ar")
    if cal.isDateInToday(date) { f.dateFormat = "'النهارده' h:mm a" }
    else if cal.isDateInYesterday(date) { f.dateFormat = "'امبارح' h:mm a" }
    else { f.dateFormat = "EEEE d MMMM yyyy" }
    return f.string(from: date)
  }
}

/// A text field that grows up to five lines (iOS 16+), single line before.
struct GrowingField: View {
  @Binding var text: String

  var body: some View {
    if #available(iOS 16.0, *) {
      TextField("رسالة نصية", text: $text, axis: .vertical)
        .lineLimit(1...5)
        .textFieldStyle(.plain)
    } else {
      TextField("رسالة نصية", text: $text).textFieldStyle(.plain)
    }
  }
}

struct DismissKeyboardOnScroll: ViewModifier {
  func body(content: Content) -> some View {
    if #available(iOS 16.0, *) {
      content.scrollDismissesKeyboard(.interactively)
    } else {
      content
    }
  }
}

/// Shows [ChatView] full screen over Flutter, sliding in like a pushed page.
///
/// "trrn/chat": Dart -> native `open` (payload), `update` (payload),
/// `close`; native -> Dart `send {address, body, subId?}`, `retry ref`,
/// `loadMore`, `select address` (new message recipient), `closed`.
final class ChatController {
  static let shared = ChatController()

  private var channel: FlutterMethodChannel?
  private var model: ChatModel?
  private weak var host: UIViewController?

  func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "trrn/chat", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "open": self.open(args)
      case "update": self.model?.update(args)
      case "close": self.dismiss(notify: false)
      default: return result(FlutterMethodNotImplemented)
      }
      result(nil)
    }
  }

  private func open(_ args: [String: Any]) {
    dismiss(notify: false)
    let model = ChatModel()
    model.composing = args["compose"] as? Bool ?? false
    model.update(args)
    self.model = model
    let view = ChatView(
      model: model,
      send: { [weak self] method, value in self?.channel?.invokeMethod(method, arguments: value) },
      close: { [weak self] in self?.dismiss(notify: true) }
    )
    let controller = UIHostingController(rootView: view)
    controller.modalPresentationStyle = .fullScreen
    guard let root = SimSettingsBridge.topController(), let window = root.view.window else { return }
    let slide = CATransition()
    slide.duration = 0.3
    slide.type = .push
    slide.subtype = .fromLeft
    slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    window.layer.add(slide, forKey: kCATransition)
    root.present(controller, animated: false)
    host = controller
  }

  private func dismiss(notify: Bool) {
    hideKeyboard()
    if let host, let window = host.view.window {
      let slide = CATransition()
      slide.duration = 0.3
      slide.type = .push
      slide.subtype = .fromRight
      slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      window.layer.add(slide, forKey: kCATransition)
      host.dismiss(animated: false)
    }
    host = nil
    model = nil
    if notify { channel?.invokeMethod("closed", arguments: nil) }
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
