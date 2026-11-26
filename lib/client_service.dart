import 'dart:async';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/io.dart';

import 'audio_choice.dart';
import 'callkit.dart';
import 'contact_book.dart';
import 'protocol.dart';
import 'messages.dart';
import 'recents.dart';
import 'sims.dart';
import 'voice.dart';
import 'voice_udp.dart';

enum LinkState { idle, searching, connecting, connected, wrongPin }

enum CallState { idle, ringing, active }

class FoundHost {
  FoundHost(this.name, this.address, this.port);
  final String name;
  final String address;
  final int port;
}

/// Runs on the phone the user carries (the iPhone in the first direction).
/// Finds the SIM phone on the local network, pairs with its PIN, and mirrors
/// calls and SMS.
class ClientService extends ChangeNotifier {
  ClientService();

  /// One per process: on the iPhone it also runs when iOS starts Trrn in the
  /// background (Bluetooth wake), before or without any screen.
  static final ClientService instance = ClientService();

  static const _ble = MethodChannel('trrn/ble');
  bool _started = false;

  /// Bluetooth LE wake channel (iPhone): keeps a link to the SIM phone that
  /// iOS maintains while Trrn is suspended, and wakes Trrn on calls and SMS.
  void _syncBle() {
    if (!Platform.isIOS) return;
    if (paired) {
      _ble.invokeMethod('start', {'pin': _pin}).catchError((_) {});
    } else {
      _ble.invokeMethod('stop').catchError((_) {});
    }
  }

  void _onBle(MethodCall call) {
    // Woken by the SIM phone (or the Bluetooth link came back): get the Wi-Fi
    // link up now instead of waiting for the next retry.
    if (!_wantConnected || state == LinkState.connected) return;
    _retry?.cancel();
    _connect();
  }

  LinkState state = LinkState.idle;
  String hostName = '';
  int hostBattery = -1;
  CallState call = CallState.idle;
  String callNumber = '';
  DateTime? callStarted;

  /// The SIM phone's call is placed but not answered yet (Telecom
  /// DIALING/CONNECTING): no timer, no microphone.
  bool connecting = false;
  bool speakerOn = false;
  String? lastError;
  final MessagesBook messages = MessagesBook();

  /// The conversation open on screen, kept fresh when the SIM phone's SMS
  /// change.
  int openThreadId = -1;
  String openAddress = '';
  final Map<String, FoundHost> found = {};
  final ContactBook contacts = ContactBook();
  final RecentsBook recents = RecentsBook();

  /// The SIM phone's SIMs and their settings.
  List<Sim> sims = [];
  SimSettings simSettings = SimSettings();

  /// The SIM the current call is on, or -1.
  int callSubId = -1;

  /// Call audio settings and state on the SIM phone (see HostService).
  String audioMethod = 'none';
  String audioShizuku = 'not_installed';
  bool audioRoot = false;
  bool audioRootGranted = false;
  bool audioRootTelephonyTx = false;
  bool audioStreaming = false;

  /// Whether the SIM phone can put this phone's voice into the call.
  bool audioUplink = false;

  /// The SIM phone's ESP32 board, if any.
  BoardState board = const BoardState();

  /// In-call controls on the SIM phone (keypad tones, mute, hold).
  bool controlsAvailable = false;
  bool muted = false;
  bool held = false;
  bool canHold = false;

  late final Voice _voice = Voice(
    onMic: (frame) {
      if (!audioStreaming ||
          !audioUplink ||
          call != CallState.active ||
          connecting) {
        return;
      }
      if (_voiceUdpUp) {
        _voiceSock!.send(
          _voiceCipher!.seal(2, _upSeq++, frame),
          _voiceHost!,
          _voicePort,
        );
        _udpUp.sent++;
        return;
      }
      _wsUp++;
      final out = Uint8List(frame.length + 1)
        ..[0] = TrrnProtocol.audioUplink
        ..setRange(1, frame.length + 1, frame);
      _channel?.sink.add(out);
    },
  );
  late final CallKit _callKit = CallKit(
    onAnswer: answer,
    onEnd: () {
      if (call != CallState.idle) hangUp();
    },
    onMute: setMute,
    onHold: setHold,
    onDtmf: sendDtmf,
  );

  String? _address;
  String? _pin;
  IOWebSocketChannel? _channel;
  StreamSubscription<Object?>? _sub;
  BonsoirDiscovery? _discovery;
  Timer? _retry;
  bool _wantConnected = false;

  Future<void> init() async {
    if (_started) return;
    _started = true;
    _callKit; // Listen for CallKit actions from the start.
    if (Platform.isIOS) {
      _ble.setMethodCallHandler((call) async => _onBle(call));
    }
    contacts.load().then((_) => notifyListeners());
    recents.load().then((_) => notifyListeners());
    messages.load().then((_) => notifyListeners());
    final prefs = await SharedPreferences.getInstance();
    _address = prefs.getString('client_address');
    _pin = prefs.getString('client_pin');
    _syncBle();
    if (_address != null && _pin != null) {
      _wantConnected = true;
      await _connect();
    } else {
      await discover();
    }
  }

  bool get paired => _address != null && _pin != null;

  Future<void> discover() async {
    await _discovery?.stop();
    found.clear();
    if (state != LinkState.connected) state = LinkState.searching;
    notifyListeners();
    final discovery = BonsoirDiscovery(type: TrrnProtocol.serviceType);
    _discovery = discovery;
    await discovery.initialize();
    discovery.eventStream!.listen((event) {
      switch (event) {
        case BonsoirDiscoveryServiceFoundEvent():
          discovery.serviceResolver.resolveService(event.service);
        case BonsoirDiscoveryServiceResolvedEvent():
          final s = event.service;
          final ip =
              s.hostAddresses.where((a) => !a.contains(':')).firstOrNull ??
              s.hostAddress;
          if (ip != null) {
            found[s.name] = FoundHost(s.name, ip, s.port);
            notifyListeners();
          }
        case BonsoirDiscoveryServiceLostEvent():
          found.remove(event.service.name);
          notifyListeners();
        default:
          break;
      }
    });
    await discovery.start();
  }

  /// Pair with a host found on the network, or typed in by hand.
  Future<void> pair(String address, String pin) async {
    _address = address.trim();
    _pin = pin.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('client_address', _address!);
    await prefs.setString('client_pin', _pin!);
    _syncBle();
    _wantConnected = true;
    await _discovery?.stop();
    _discovery = null;
    await _connect();
  }

  Future<void> forget() async {
    // Tell the SIM phone, so it forgets this phone and shows its code again.
    _send(TrrnProtocol.unpair);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    _wantConnected = false;
    _retry?.cancel();
    await _sub?.cancel();
    await _channel?.sink.close();
    _channel = null;
    _address = null;
    _pin = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('client_address');
    await prefs.remove('client_pin');
    _syncBle();
    state = LinkState.idle;
    notifyListeners();
    await discover();
  }

  Future<void> _connect() async {
    if (_address == null || _pin == null) return;
    _retry?.cancel();
    state = LinkState.connecting;
    lastError = null;
    notifyListeners();
    final address = _address!.contains(':')
        ? _address!
        : '${_address!}:${TrrnProtocol.port}';
    try {
      final socket = await WebSocket.connect('ws://$address')
          .timeout(const Duration(seconds: 6));
      socket.pingInterval = const Duration(seconds: 10);
      final channel = IOWebSocketChannel(socket);
      _channel = channel;
      _sub = channel.stream.listen(
        _onFrame,
        onDone: _onClosed,
        onError: (_) => _onClosed(),
      );
      channel.sink.add(
        TrrnProtocol.encode(TrrnProtocol.hello, {
          'pin': _pin,
          'device': Platform.isIOS ? 'iPhone' : 'Android',
          'v': TrrnProtocol.version,
        }),
      );
    } catch (e) {
      lastError = '$e';
      _onClosed();
    }
  }

  void _onClosed() {
    _sub?.cancel();
    _channel = null;
    if (state != LinkState.wrongPin) state = LinkState.connecting;
    // Keep the call screen up: the call goes on on the SIM phone even if the
    // link drops, and the welcome message on reconnect says where it stands.
    notifyListeners();
    if (_wantConnected && state != LinkState.wrongPin) {
      _retry = Timer(const Duration(seconds: 3), _connect);
    }
  }

  void _onFrame(Object? frame) {
    if (frame is List<int>) {
      if (frame.isNotEmpty && frame[0] == TrrnProtocol.audioDownlink) {
        _wsDown++;
        _voice.play(Uint8List.sublistView(Uint8List.fromList(frame), 1));
      }
      return;
    }
    final msg = TrrnProtocol.decode(frame);
    if (msg == null) return;
    switch (msg['t']) {
      case TrrnProtocol.welcome:
        state = LinkState.connected;
        hostName = '${msg['host'] ?? ''}';
        hostBattery = (msg['battery'] as num?)?.toInt() ?? -1;
        callSubId = (msg['subId'] as num?)?.toInt() ?? -1;
        _applyCall(msg['call'], '${msg['number'] ?? ''}');
      case TrrnProtocol.denied:
        state = LinkState.wrongPin;
        _wantConnected = false;
      case TrrnProtocol.status:
        hostBattery = (msg['battery'] as num?)?.toInt() ?? hostBattery;
      case TrrnProtocol.controls:
        controlsAvailable = msg['available'] == true;
        muted = msg['muted'] == true;
        held = msg['held'] == true;
        canHold = msg['canHold'] == true;
        _callKit.setMuted(muted);
      case TrrnProtocol.audio:
        audioMethod = '${msg['method'] ?? 'none'}';
        audioShizuku = '${msg['shizuku'] ?? 'not_installed'}';
        audioRoot = msg['root'] == true;
        audioRootGranted = msg['rootGranted'] == true;
        audioRootTelephonyTx = msg['rootTelephonyTx'] == true;
        audioStreaming = msg['streaming'] == true;
        audioUplink = msg['uplink'] == true;
        _voicePort = (msg['udp'] as num?)?.toInt() ?? TrrnProtocol.voicePort;
        board = BoardState.fromJson(msg['board']);
        _syncVoice();
      case TrrnProtocol.sims:
        sims = [
          for (final s in (msg['list'] as List?) ?? const []) Sim.fromJson(s),
        ];
        simSettings = SimSettings.fromJson(msg['settings']);
      case TrrnProtocol.call:
        callSubId = (msg['subId'] as num?)?.toInt() ?? -1;
        _applyCall(
          msg['state'],
          '${msg['number'] ?? ''}',
          '${msg['phase'] ?? ''}',
        );
      case TrrnProtocol.contacts:
        contacts.setHost((msg['list'] as List?) ?? const []);
      case TrrnProtocol.recents:
        recents.set((msg['list'] as List?) ?? const []);
      case TrrnProtocol.sms:
        // The conversation list follows from the SIM phone's SMS database.
        _send(TrrnProtocol.threadsGet);
      case TrrnProtocol.threads:
        messages.setThreads((msg['list'] as List?) ?? const []).then((_) {
          _resolveOpenThread();
          if (openThreadId >= 0 || openAddress.isNotEmpty) _requestThread();
          notifyListeners();
        });
      case TrrnProtocol.thread:
        final id = (msg['threadId'] as num?)?.toInt() ?? -1;
        final before = (msg['before'] as num?)?.toInt();
        final list = (msg['list'] as List?) ?? const [];
        var threadId = id;
        if (threadId < 0 && list.isNotEmpty) {
          threadId = Sms.fromJson(list.first).threadId;
          if (numberKey('${msg['address']}') == numberKey(openAddress)) {
            openThreadId = threadId;
          }
        }
        messages
            .setThread(threadId, before, list)
            .then((_) => notifyListeners());
      case TrrnProtocol.smsStatus:
        final ref = '${msg['ref'] ?? ''}';
        messages.setStatus(
          ref,
          '${msg['status'] ?? 'sent'}',
          error: '${msg['error'] ?? ''}',
        );
        if (msg['status'] == 'sent') _requestThread();
      case TrrnProtocol.result:
        if (msg['ok'] != true) {
          lastError =
              'الأمر ${msg['cmd']} ما اشتغلش (${msg['error'] ?? 'غير معروف'})';
        }
    }
    notifyListeners();
  }

  void _applyCall(Object? s, String number, [String phase = '']) {
    final before = call;
    if (number.isNotEmpty) callNumber = number;
    if (s == 'ringing') {
      call = CallState.ringing;
      if (before != CallState.ringing) {
        _callKit.incoming(callNumber, contacts.nameFor(callNumber));
      }
    } else if (s == 'active') {
      // Off-hook on the SIM phone; the timer starts when the other side
      // answers (phase active), or at once when the phase is unknown.
      connecting = phase == 'dialing';
      call = CallState.active;
      if (connecting) callStarted = null;
      if (!connecting && callStarted == null) {
        callStarted = DateTime.now();
        _callKit.active();
      }
    } else {
      call = CallState.idle;
      connecting = false;
      callStarted = null;
      speakerOn = false;
      if (before != CallState.idle) _callKit.ended();
    }
    _syncVoice();
  }

  // ---- call audio over UDP (voice_udp.dart), WebSocket as fallback ----

  RawDatagramSocket? _voiceSock;
  VoiceCipher? _voiceCipher;
  InternetAddress? _voiceHost;
  int _voicePort = TrrnProtocol.voicePort;
  DateTime? _voiceReply;
  Timer? _voiceHello;
  int _upSeq = 0;
  int _helloSeq = 0;
  int _wsUp = 0;
  int _wsDown = 0;
  final _udpUp = VoiceCounters('udp mic to SIM phone');
  final _udpDown = VoiceCounters('udp voice from SIM phone');

  bool get _voiceUdpUp =>
      _voiceSock != null &&
      _voiceReply != null &&
      DateTime.now().difference(_voiceReply!).inSeconds < 3;

  Future<void> _startVoiceUdp() async {
    if (_voiceHello != null || _address == null || _pin == null) return;
    final host = _address!.split(':').first;
    try {
      _voiceHost = (await InternetAddress.lookup(host)).first;
      final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      markVoice(sock);
      _voiceSock = sock;
      _voiceCipher = VoiceCipher(_pin!);
      sock.listen((e) {
        if (e != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = sock.receive()) != null) {
          _onVoicePacket(d!);
        }
      });
    } catch (e) {
      debugPrint('[TrrnVoiceUdp] $e');
      return;
    }
    var tick = 0;
    _voiceHello = Timer.periodic(const Duration(seconds: 1), (_) {
      // Hello keeps the SIM phone sending here (and Wi-Fi awake).
      _voiceSock?.send(
        _voiceCipher!.seal(3, _helloSeq++, Uint8List(0)),
        _voiceHost!,
        _voicePort,
      );
      if (++tick % 5 == 0) {
        debugPrint(
          '[TrrnVoiceUdp] 5s: ${_udpDown.take()}; ${_udpUp.take()}; '
          'websocket voice in $_wsDown, mic out $_wsUp; '
          'udp ${_voiceUdpUp ? 'up' : 'down'}',
        );
        _wsUp = _wsDown = 0;
      }
    });
  }

  void _stopVoiceUdp() {
    _voiceHello?.cancel();
    _voiceHello = null;
    _voiceSock?.close();
    _voiceSock = null;
    _voiceReply = null;
    _udpDown.reset();
  }

  void _onVoicePacket(Datagram d) {
    final opened = _voiceCipher?.open(d.data);
    if (opened == null) return;
    final (direction, seq, payload) = opened;
    _voiceReply = DateTime.now();
    if (direction == 1 && _udpDown.arrived(seq)) _voice.play(payload);
  }

  /// Runs this phone's speaker and microphone while the SIM phone streams
  /// an active call's audio.
  void _syncVoice() {
    if (audioStreaming && call != CallState.idle) {
      _startVoiceUdp();
    } else {
      _stopVoiceUdp();
    }
    if (audioStreaming && call == CallState.active) {
      _voice.start(mic: audioUplink);
    } else {
      _voice.stop();
    }
  }

  /// Plays a keypad tone on the call (for menus like 111).
  void sendDtmf(String digit) => _send(TrrnProtocol.dtmf, {'digit': digit});

  void setMute(bool on) {
    if (muted == on) return;
    muted = on;
    _send(TrrnProtocol.mute, {'on': on});
    _callKit.setMuted(on);
    notifyListeners();
  }

  void setHold(bool on) {
    if (held == on) return;
    held = on;
    _send(TrrnProtocol.hold, {'on': on});
    notifyListeners();
  }

  /// Chooses how call audio travels (on the SIM phone).
  void setAudioMethod(String method) {
    audioMethod = method;
    _send(TrrnProtocol.audioSettings, {'method': method});
    notifyListeners();
  }

  /// The name to show for a number (see [ContactBook.nameFor]).
  String nameFor(String number) => contacts.nameFor(number);

  /// The name for a call-log row: this phone's contact, the SIM phone's
  /// contact (or the name its call log stored), or the number.
  String nameForCall(CallEntry c) {
    final name = contacts.nameFor(c.number);
    if (name != c.number || c.name.isEmpty) {
      return name.isEmpty ? 'رقم مجهول' : name;
    }
    return c.name;
  }

  Future<void> hideRecents(Iterable<int> ids) async {
    await recents.hide(ids);
    notifyListeners();
  }

  Future<void> markMissedSeen() async {
    final before = recents.unseenMissed;
    await recents.markSeen();
    if (before != 0) notifyListeners();
  }

  /// Asks the SIM phone to send its contacts again.
  void refreshContacts() => _send(TrrnProtocol.contactsGet);

  void _send(String type, [Map<String, Object?> fields = const {}]) {
    _channel?.sink.add(TrrnProtocol.encode(type, fields));
  }

  void answer() => _send(TrrnProtocol.answer);
  void hangUp() => _send(TrrnProtocol.hangUp);

  /// The SIM's short badge ("1", "2") when the SIM phone has more than one
  /// SIM, else empty.
  String simBadge(int subId) {
    if (sims.length < 2) return '';
    return sims.where((s) => s.subId == subId).firstOrNull?.badge ?? '';
  }

  /// Whether to ask which SIM before a new call / message.
  bool get askCallSim =>
      sims.length > 1 && simSettings.callSim == SimChoice.ask;
  bool get askSmsSim => sims.length > 1 && simSettings.smsSim == SimChoice.ask;

  /// Changes the SIM settings on the SIM phone.
  void updateSimSettings(SimSettings settings) {
    simSettings = settings;
    _send(TrrnProtocol.simSettings, {'settings': settings.toJson()});
    notifyListeners();
  }

  void dial(String number, {int? subId}) {
    if (number.trim().isEmpty) return;
    callNumber = number.trim();
    callSubId = subId ?? -1;
    _send(TrrnProtocol.dial, {'number': callNumber, 'subId': ?subId});
    _callKit.outgoing(callNumber, contacts.nameFor(callNumber));
  }

  void toggleSpeaker() {
    speakerOn = !speakerOn;
    _send(TrrnProtocol.speaker, {'on': speakerOn});
    notifyListeners();
  }

  /// Opens a conversation by thread id, or by address for a new one.
  Future<void> openThread(int threadId, String address) async {
    openThreadId = threadId;
    openAddress = address;
    _resolveOpenThread();
    await messages.loadCached(openThreadId);
    if (openThreadId >= 0) await messages.markRead(openThreadId);
    _requestThread();
    notifyListeners();
  }

  void closeThread() {
    openThreadId = -1;
    openAddress = '';
    notifyListeners();
  }

  void loadOlder() {
    final oldest = messages.oldest(openThreadId);
    if (oldest == null) return;
    _send(TrrnProtocol.threadGet, {
      'threadId': openThreadId,
      'address': openAddress,
      'before': oldest.millisecondsSinceEpoch,
    });
  }

  Future<void> markThreadRead(int threadId) async {
    await messages.markRead(threadId);
    notifyListeners();
  }

  Future<void> hideThread(int threadId) async {
    await messages.hide(threadId);
    notifyListeners();
  }

  void _resolveOpenThread() {
    if (openThreadId < 0 && openAddress.isNotEmpty) {
      openThreadId = messages.threadFor(openAddress)?.threadId ?? -1;
    }
  }

  void _requestThread() {
    if (openThreadId < 0 && openAddress.isEmpty) return;
    _send(TrrnProtocol.threadGet, {
      'threadId': openThreadId,
      'address': openAddress,
    });
  }

  int _refs = 0;

  /// Sends an SMS; it shows as "sending" until the SIM phone reports back.
  void sendSms(String to, String body, {int? subId}) {
    if (to.trim().isEmpty || body.trim().isEmpty) return;
    final ref = '${DateTime.now().microsecondsSinceEpoch}-${_refs++}';
    messages.addPending(
      Sms(
        id: -1,
        threadId: openThreadId,
        address: to.trim(),
        body: body,
        time: DateTime.now(),
        outgoing: true,
        status: 'sending',
        subId: subId ?? -1,
        ref: ref,
      ),
    );
    _send(TrrnProtocol.sendSms, {
      'to': to.trim(),
      'body': body,
      'subId': ?subId,
      'ref': ref,
    });
    // Never leave a message "sending" forever (link dropped, no reply).
    Timer(const Duration(seconds: 60), () {
      if (messages.pending(ref)?.status == 'sending') {
        messages.setStatus(ref, 'failed', error: 'ما وصلش رد من تليفون الخط');
        notifyListeners();
      }
    });
    notifyListeners();
  }

  /// Sends a failed message again: one being sent from here, or one the SIM
  /// phone's database marks as failed.
  void retryMessage(String key) {
    final address = openAddress.isNotEmpty
        ? openAddress
        : (messages.threads
                  .where((t) => t.threadId == openThreadId)
                  .firstOrNull
                  ?.address ??
              '');
    final m = messages
        .messagesFor(openThreadId, address)
        .where((m) => m.key == key)
        .firstOrNull;
    if (m == null) return;
    if (m.ref.isNotEmpty) messages.removePending(m.ref);
    sendSms(m.address, m.body, subId: m.subId >= 0 ? m.subId : null);
  }

  /// Sends a failed message again.
  void retrySms(String ref) {
    final p = messages.pending(ref);
    if (p == null) return;
    messages.removePending(ref);
    sendSms(p.address, p.body, subId: p.subId >= 0 ? p.subId : null);
  }

  @override
  void dispose() {
    _retry?.cancel();
    _sub?.cancel();
    _channel?.sink.close();
    _discovery?.stop();
    super.dispose();
  }
}
