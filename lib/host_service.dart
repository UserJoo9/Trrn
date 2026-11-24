import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'protocol.dart';

/// Runs on the SIM phone (Android). Listens for call and SMS events from the
/// native side and serves them to paired clients over a local WebSocket.
class HostService extends ChangeNotifier {
  HostService._();

  /// One server per process. It outlives the UI: on Android the Flutter engine
  /// is owned by the Application and kept alive by a foreground service, so
  /// closing the screen does not stop the link to the other phone.
  static final HostService instance = HostService._();

  static const _methods = MethodChannel('trrn/telephony');
  static const _events = EventChannel('trrn/events');

  String pin = '';
  String deviceName = 'Android';
  List<String> addresses = [];
  List<String> missingPermissions = [];
  bool running = false;
  String? error;
  final List<String> log = [];

  HttpServer? _server;
  BonsoirBroadcast? _broadcast;
  StreamSubscription<Object?>? _nativeEvents;
  Timer? _statusTimer;
  final Set<WebSocket> _clients = {};
  final Map<WebSocket, String> _clientNames = {};
  Future<void>? _starting;

  /// The last call event from Android, so a client that (re)connects mid-call
  /// gets the current call state in its welcome message.
  Map<String, Object?>? _lastCall;

  int get clientCount => _clients.length;
  Iterable<String> get clientNames => _clientNames.values;

  Future<void> start() {
    if (running) return Future.value();
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    error = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      pin = prefs.getString('host_pin') ?? _newPin();
      await prefs.setString('host_pin', pin);
      deviceName =
          await _methods.invokeMethod<String>('deviceName') ?? deviceName;

      await refreshPermissions();
      // Keep the process (and this server) alive when the UI is closed.
      await _methods.invokeMethod('startService');

      _nativeEvents = _events.receiveBroadcastStream().listen(_onNativeEvent);

      _server = await HttpServer.bind(
        InternetAddress.anyIPv4,
        TrrnProtocol.port,
        shared: true,
      );
      _server!.listen(_onRequest);

      _broadcast = BonsoirBroadcast(
        service: BonsoirService(
          name: 'Trrn $deviceName',
          type: TrrnProtocol.serviceType,
          port: TrrnProtocol.port,
          attributes: {'v': '${TrrnProtocol.version}'},
        ),
      );
      await _broadcast!.initialize();
      await _broadcast!.start();

      addresses = await _localAddresses();
      _statusTimer = Timer.periodic(
        const Duration(minutes: 1),
        (_) => _sendStatus(),
      );
      running = true;
      _log('السيرفر شغال على المنفذ ${TrrnProtocol.port}');
    } catch (e) {
      error = '$e';
      _log('خطأ: $e');
      await stop();
    }
    notifyListeners();
  }

  Future<void> stop() async {
    _statusTimer?.cancel();
    await _nativeEvents?.cancel();
    _nativeEvents = null;
    for (final ws in _clients.toList()) {
      await ws.close();
    }
    _clients.clear();
    _clientNames.clear();
    await _broadcast?.stop();
    _broadcast = null;
    await _server?.close(force: true);
    _server = null;
    running = false;
    _lastCall = null;
    try {
      await _methods.invokeMethod('stopService');
    } on PlatformException {
      // Nothing to stop.
    }
    notifyListeners();
  }

  /// Asks for the Android permissions and battery exemption. Needs the
  /// screen to be showing, so the host screen calls it as well as [start].
  Future<void> requestPermissions() async {
    await _methods.invokeMethod('requestPermissions');
    await _methods.invokeMethod('requestIgnoreBatteryOptimizations');
    await refreshPermissions();
  }

  Future<void> refreshPermissions() async {
    final missing = await _methods.invokeListMethod<String>(
      'missingPermissions',
    );
    missingPermissions = (missing ?? []).map((p) => p.split('.').last).toList();
    notifyListeners();
  }

  Future<void> resetPin() async {
    pin = _newPin();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('host_pin', pin);
    for (final ws in _clients.toList()) {
      await ws.close(4001, 'pin changed');
    }
    notifyListeners();
  }

  String _newPin() => (Random.secure().nextInt(900000) + 100000).toString();

  Future<void> _onRequest(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      request.response
        ..statusCode = HttpStatus.ok
        ..write('Trrn host')
        ..close();
      return;
    }
    final ws = await WebSocketTransformer.upgrade(request);
    ws.pingInterval = const Duration(seconds: 10);
    var authed = false;
    // A client that does not say hello with the right PIN within 10s is dropped.
    final authTimer = Timer(const Duration(seconds: 10), () {
      if (!authed) ws.close(4000, 'no hello');
    });

    ws.listen(
      (frame) async {
        final msg = TrrnProtocol.decode(frame);
        if (msg == null) return;
        if (!authed) {
          if (msg['t'] == TrrnProtocol.hello && msg['pin'] == pin) {
            authed = true;
            authTimer.cancel();
            _clients.add(ws);
            _clientNames[ws] = '${msg['device'] ?? 'جهاز'}';
            ws.add(
              TrrnProtocol.encode(TrrnProtocol.welcome, {
                'host': deviceName,
                'battery': await _battery(),
                'call': _lastCall?['state'] ?? 'idle',
                'number': _lastCall?['number'] ?? '',
              }),
            );
            _log('اتوصل: ${_clientNames[ws]}');
            notifyListeners();
            await _sendContacts(ws);
            await _sendRecents(ws);
          } else {
            ws.add(
              TrrnProtocol.encode(TrrnProtocol.denied, {'reason': 'wrong_pin'}),
            );
            await ws.close(4003, 'wrong pin');
          }
          return;
        }
        await _onCommand(ws, msg);
      },
      onDone: () {
        authTimer.cancel();
        if (_clients.remove(ws)) _log('اتفصل: ${_clientNames[ws]}');
        _clientNames.remove(ws);
        notifyListeners();
      },
      onError: (_) {},
      cancelOnError: true,
    );
  }

  Future<void> _onCommand(WebSocket ws, Map<String, Object?> msg) async {
    final type = msg['t'] as String;
    String method;
    Map<String, Object?> args = {};
    switch (type) {
      case TrrnProtocol.answer:
        method = 'answer';
      case TrrnProtocol.hangUp:
        method = 'hangUp';
      case TrrnProtocol.dial:
        method = 'dial';
        args = {'number': msg['number']};
      case TrrnProtocol.sendSms:
        method = 'sendSms';
        args = {'to': msg['to'], 'body': msg['body']};
      case TrrnProtocol.speaker:
        method = 'setSpeaker';
        args = {'on': msg['on'] == true};
      case TrrnProtocol.contactsGet:
        await _sendContacts(ws);
        return;
      case TrrnProtocol.recentsGet:
        await _sendRecents(ws);
        return;
      default:
        return;
    }
    _log('أمر من الآيفون: $type');
    try {
      final ok = await _methods.invokeMethod<bool>(method, args) ?? false;
      ws.add(TrrnProtocol.encode(TrrnProtocol.result, {'cmd': type, 'ok': ok}));
    } on PlatformException catch (e) {
      ws.add(
        TrrnProtocol.encode(TrrnProtocol.result, {
          'cmd': type,
          'ok': false,
          'error': e.code,
        }),
      );
      _log('فشل $type: ${e.message}');
    }
  }

  void _onNativeEvent(Object? event) {
    if (event is! Map) return;
    final fields = event.map((k, v) => MapEntry('$k', v as Object?));
    final type = fields.remove('t') as String?;
    if (type == null) return;
    if (type == 'recents_changed') {
      for (final ws in _clients.toList()) {
        _sendRecents(ws);
      }
      return;
    }
    if (type == TrrnProtocol.call) {
      _lastCall = fields['state'] == 'idle' ? null : Map.of(fields);
      _log('مكالمة: ${fields['state']} ${fields['number']}');
    } else if (type == TrrnProtocol.sms) {
      _log('رسالة من ${fields['from']}');
    }
    _broadcastToClients(TrrnProtocol.encode(type, fields));
  }

  /// Sends this phone's contacts to one client. Skipped quietly without the
  /// contacts permission.
  Future<void> _sendContacts(WebSocket ws) async {
    try {
      final list = await _methods.invokeListMethod<Object?>('contacts') ?? [];
      ws.add(TrrnProtocol.encode(TrrnProtocol.contacts, {'list': list}));
    } on PlatformException catch (e) {
      _log('الأسماء: ${e.message}');
    }
  }

  /// Sends the call log to one client. Skipped quietly without permission.
  Future<void> _sendRecents(WebSocket ws) async {
    try {
      final list = await _methods.invokeListMethod<Object?>('recents') ?? [];
      ws.add(TrrnProtocol.encode(TrrnProtocol.recents, {'list': list}));
    } on PlatformException catch (e) {
      _log('سجل المكالمات: ${e.message}');
    }
  }

  Future<void> _sendStatus() async {
    if (_clients.isEmpty) return;
    _broadcastToClients(
      TrrnProtocol.encode(TrrnProtocol.status, {'battery': await _battery()}),
    );
  }

  void _broadcastToClients(String frame) {
    for (final ws in _clients) {
      ws.add(frame);
    }
  }

  Future<int> _battery() async {
    try {
      return await _methods.invokeMethod<int>('battery') ?? -1;
    } on PlatformException {
      return -1;
    }
  }

  Future<List<String>> _localAddresses() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    return [
      for (final i in interfaces)
        for (final a in i.addresses)
          if (!a.isLoopback) a.address,
    ];
  }

  void _log(String line) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    log.insert(0, '$hh:$mm  $line');
    if (log.length > 100) log.removeLast();
    notifyListeners();
  }
}
