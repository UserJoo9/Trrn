import 'dart:async';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/io.dart';

import 'callkit.dart';
import 'contact_book.dart';
import 'protocol.dart';
import 'recents.dart';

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
  LinkState state = LinkState.idle;
  String hostName = '';
  int hostBattery = -1;
  CallState call = CallState.idle;
  String callNumber = '';
  DateTime? callStarted;
  bool speakerOn = false;
  String? lastError;
  final List<SmsMessage> inbox = [];
  final Map<String, FoundHost> found = {};
  final ContactBook contacts = ContactBook();
  final RecentsBook recents = RecentsBook();
  late final CallKit _callKit = CallKit(
    onAnswer: answer,
    onEnd: () {
      if (call != CallState.idle) hangUp();
    },
  );

  String? _address;
  String? _pin;
  IOWebSocketChannel? _channel;
  StreamSubscription<Object?>? _sub;
  BonsoirDiscovery? _discovery;
  Timer? _retry;
  bool _wantConnected = false;

  Future<void> init() async {
    _callKit; // Listen for CallKit actions from the start.
    contacts.load().then((_) => notifyListeners());
    recents.load().then((_) => notifyListeners());
    final prefs = await SharedPreferences.getInstance();
    _address = prefs.getString('client_address');
    _pin = prefs.getString('client_pin');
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
    _wantConnected = true;
    await _discovery?.stop();
    _discovery = null;
    await _connect();
  }

  Future<void> forget() async {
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
    state = LinkState.idle;
    inbox.clear();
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
    final msg = TrrnProtocol.decode(frame);
    if (msg == null) return;
    switch (msg['t']) {
      case TrrnProtocol.welcome:
        state = LinkState.connected;
        hostName = '${msg['host'] ?? ''}';
        hostBattery = (msg['battery'] as num?)?.toInt() ?? -1;
        _applyCall(msg['call'], '${msg['number'] ?? ''}');
      case TrrnProtocol.denied:
        state = LinkState.wrongPin;
        _wantConnected = false;
      case TrrnProtocol.status:
        hostBattery = (msg['battery'] as num?)?.toInt() ?? hostBattery;
      case TrrnProtocol.call:
        _applyCall(msg['state'], '${msg['number'] ?? ''}');
      case TrrnProtocol.contacts:
        contacts.setHost((msg['list'] as List?) ?? const []);
      case TrrnProtocol.recents:
        recents.set((msg['list'] as List?) ?? const []);
      case TrrnProtocol.sms:
        inbox.insert(
          0,
          SmsMessage(
            from: '${msg['from']}',
            body: '${msg['body']}',
            time: DateTime.fromMillisecondsSinceEpoch(
              (msg['ts'] as num?)?.toInt() ?? 0,
            ),
          ),
        );
      case TrrnProtocol.result:
        if (msg['ok'] != true) {
          lastError =
              'الأمر ${msg['cmd']} ما اشتغلش (${msg['error'] ?? 'غير معروف'})';
        }
    }
    notifyListeners();
  }

  void _applyCall(Object? s, String number) {
    final before = call;
    if (number.isNotEmpty) callNumber = number;
    if (s == 'ringing') {
      call = CallState.ringing;
      if (before != CallState.ringing) {
        _callKit.incoming(callNumber, contacts.nameFor(callNumber));
      }
    } else if (s == 'active') {
      if (call != CallState.active) callStarted = DateTime.now();
      call = CallState.active;
      if (before != CallState.active) _callKit.active();
    } else {
      call = CallState.idle;
      callStarted = null;
      speakerOn = false;
      if (before != CallState.idle) _callKit.ended();
    }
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

  void dial(String number) {
    if (number.trim().isEmpty) return;
    callNumber = number.trim();
    _send(TrrnProtocol.dial, {'number': callNumber});
    _callKit.outgoing(callNumber, contacts.nameFor(callNumber));
  }

  void toggleSpeaker() {
    speakerOn = !speakerOn;
    _send(TrrnProtocol.speaker, {'on': speakerOn});
    notifyListeners();
  }

  void sendSms(String to, String body) {
    if (to.trim().isEmpty || body.trim().isEmpty) return;
    _send(TrrnProtocol.sendSms, {'to': to.trim(), 'body': body});
    inbox.insert(
      0,
      SmsMessage(
        from: to.trim(),
        body: body,
        time: DateTime.now(),
        outgoing: true,
      ),
    );
    notifyListeners();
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
