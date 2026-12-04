import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'voice_udp.dart';

/// How the SIM phone talks to the board. UDP over Wi-Fi today; a USB serial
/// transport (usb-serial-for-android) can implement the same interface for
/// setup over a cable (WIFI / REBOOT commands, later flashing).
abstract class BoardTransport {
  /// Sends a text command (`ANSWER`, `HANGUP`, `DIAL:<n>`, `STATUS`,
  /// `WIFI:<ssid>\t<password>`, `WIFI:CLEAR`, `REBOOT`).
  void command(String text);
}

/// The ESP32 bridge ("Trrn Bridge"), seen from the SIM phone.
///
/// It is a Bluetooth hands-free device for this phone, so the phone sends a
/// call's audio to it, and it relays that audio to us over UDP (and plays
/// what we send into the call). See firmware/README.md on branch
/// firmware-phase0:
///  - UDP 47802: beacon `TRRN-BRIDGE v1 <name> port=47801` every 2 s;
///  - UDP 47801: 'H' hello (we get the audio), 'A' PCM16 mono at 8 or
///    16 kHz, 'C' text command, 'E' JSON event.
class BoardLink extends ChangeNotifier implements BoardTransport {
  static const beaconPort = 47802;

  RawDatagramSocket? _beacon;
  RawDatagramSocket? _sock;
  Timer? _timer;

  InternetAddress? address;
  int port = 47801;
  String name = '';
  DateTime? _lastBeacon;
  DateTime? _lastEvent;

  /// From the board's status events.
  String firmware = '';
  String wifi = '';
  String ip = '';

  /// connected, known (paired, not connected) or unpaired.
  String bluetooth = '';

  /// 0 without a call audio link, else 8000 or 16000.
  int audioRate = 0;

  /// Whether ESP32 Eco low-power mode is enabled (scales CPU & Wi-Fi PS when idle).
  bool eco = true;

  void setEco(bool on) {
    eco = on;
    notifyListeners();
    command(on ? 'ECO:1' : 'ECO:0');
  }

  /// Firmware update steps from the board over the cable (BoardUpdater).
  void Function(Map<String, Object?> event)? onOta;

  /// Sends a raw packet to the board (the cable when it is up).
  void sendPacket(Uint8List data) => _send(data);

  /// Networks the board can see (2.4 GHz only), from SCAN.
  List<({String ssid, int rssi, int channel})> networks = [];
  bool scanning = false;

  /// Asks the board which Wi-Fi networks it can join.
  void scan() {
    scanning = true;
    notifyListeners();
    command('SCAN');
  }

  /// The last text reply to a command ("OK", "ERR ...").
  String lastReply = '';

  /// Call audio from the board, always converted to 16 kHz.
  void Function(Uint8List pcm16k)? onAudio;

  /// Human-readable diagnostic lines for HostService.log.
  void Function(String line)? onLog;

  bool get found {
    if (cableUp) return true;
    final seen = _lastBeacon ?? _lastEvent;
    return seen != null && DateTime.now().difference(seen).inSeconds < 10;
  }

  // ---- the board on a USB OTG cable (BoardUsb.kt / firmware bridge_usb.c) ----

  static const _usbEvents = EventChannel('trrn/board_usb_events');
  static const _usbMethods = MethodChannel('trrn/board_usb');

  /// none, no_permission or open.
  String usb = 'none';
  DateTime? _lastUsbPacket;
  StreamSubscription<Object?>? _usbSub;

  /// The board answers on the cable: everything goes there, Wi-Fi unused.
  bool get cableUp =>
      usb == 'open' &&
      _lastUsbPacket != null &&
      DateTime.now().difference(_lastUsbPacket!).inSeconds < 8;

  void _listenUsb() {
    _usbSub ??= _usbEvents.receiveBroadcastStream().listen((e) {
      if (e is Uint8List) {
        final was = cableUp;
        _lastUsbPacket = DateTime.now();
        _onData(e);
        if (!was) notifyListeners();
      } else if (e is Map) {
        final prevUsb = usb;
        usb = '${e['usb'] ?? 'none'}';
        if (usb != prevUsb) {
          if (usb == 'open') {
            onLog?.call('كابل البوردة: متوصل');
          } else if (prevUsb == 'open') {
            onLog?.call('كابل البوردة: اتفصل ($usb)');
          }
        }
        if (usb == 'open') {
          // Say hello on the cable right away (the board answers with its status).
          _usbMethods.invokeMethod('send', {
            'data': Uint8List.fromList([0x48]),
          });
          Future<void>.delayed(
            const Duration(milliseconds: 500),
            () => command('STATUS'),
          );
        }
        notifyListeners();
      }
    });
  }

  bool get callLinkReady {
    final ready = found && bluetooth == 'connected';
    if (ready) _readyAt = DateTime.now();
    return ready;
  }

  DateTime? _readyAt;

  /// Ready now or a moment ago: a board that restarts mid-call is back in a
  /// few seconds, so the call is not taken off it (and the dark screen not
  /// dropped) for that.
  bool get callLinkRecent =>
      callLinkReady ||
      (_readyAt != null && DateTime.now().difference(_readyAt!).inSeconds < 20);

  // ---- setup over Bluetooth (BoardSerial.kt / firmware bridge_spp.c) ----

  static const _bt = MethodChannel('trrn/board_bt');

  /// This phone is paired with the board, so setup commands can go over
  /// Bluetooth when the board is on no Wi-Fi network (firmware 1.6+).
  bool btPaired = false;
  bool _btBusy = false;

  /// Why the board's last attempt to join Wi-Fi failed (ESP-IDF reason), 0
  /// when it joined.
  int wifiErr = 0;

  /// How setup commands reach the board: wifi, bluetooth or none.
  String get channel => cableUp
      ? 'usb'
      : found
      ? 'wifi'
      : (btPaired ? 'bluetooth' : 'none');
  bool get reachable => found || btPaired;

  Future<void> refreshBluetooth() async {
    try {
      btPaired = await _bt.invokeMethod<bool>('available') ?? false;
    } on PlatformException {
      btPaired = false;
    }
    notifyListeners();
  }

  Future<void> _btCommand(String text) async {
    if (_btBusy) {
      // One at a time over the serial channel.
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    _btBusy = true;
    try {
      final reply = await _bt.invokeMethod<String>('command', {'text': text});
      if (reply == null) {
        if (text == 'SCAN') scanning = false;
        lastReply = 'ERR bluetooth';
        notifyListeners();
        return;
      }
      if (reply.startsWith('{')) {
        try {
          _onEvent(jsonDecode(reply) as Map<String, Object?>);
        } on FormatException {
          // Ignore a broken reply.
        }
      } else {
        _onEvent({'t': 'reply', 'text': reply});
      }
    } on PlatformException {
      lastReply = 'ERR bluetooth';
      notifyListeners();
    } finally {
      _btBusy = false;
    }
  }

  Future<void> start() async {
    if (_sock != null) return;
    refreshBluetooth();
    _listenUsb();
    try {
      _beacon = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        beaconPort,
        reuseAddress: true,
      );
      _beacon!.broadcastEnabled = true;
      _beacon!.listen((e) {
        if (e != RawSocketEvent.read) return;
        final d = _beacon!.receive();
        if (d != null) _onBeacon(d);
      });
      _sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      markVoice(_sock!);
      _sock!.listen((e) {
        if (e != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = _sock!.receive()) != null) {
          _onPacket(d!);
        }
      });
    } on SocketException catch (e) {
      debugPrint('board link: $e');
    }
    var tick = 0;
    var wasFound = false;
    _timer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (onOta != null) return;
      // If USB dropped transiently while still attached & permitted, reopen silently.
      if (usb == 'none') {
        _usbMethods.invokeMethod('reopenIfPermitted').catchError((_) {});
      }
      tick++;
      // During calls send hello every 2 s; when idle send every 4 s so the
      // ESP32 radio stays asleep longer in Eco mode.
      if (audioRate != 0 || tick.isEven) {
        _send(Uint8List.fromList([0x48]));
      }
      if (tick % 5 == 0) command('STATUS');
      if (found != wasFound) {
        wasFound = found;
        notifyListeners();
      }
    });
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _beacon?.close();
    _sock?.close();
    _beacon = null;
    _sock = null;
  }

  void _onBeacon(Datagram d) {
    final text = utf8.decode(d.data, allowMalformed: true);
    if (!text.startsWith('TRRN-BRIDGE v1 ')) return;
    final m = RegExp(r'^TRRN-BRIDGE v1 (.*) port=(\d+)$').firstMatch(text);
    final first = address == null;
    address = d.address;
    if (m != null) {
      name = m.group(1)!;
      port = int.parse(m.group(2)!);
    }
    _lastBeacon = DateTime.now();
    if (first) {
      _send(Uint8List.fromList([0x48]));
      notifyListeners();
    }
  }

  void _onPacket(Datagram d) {
    // While the board is on the cable, ignore it on Wi-Fi.
    if (cableUp) return;
    _onData(d.data);
  }

  void _onData(Uint8List data) {
    if (data.isEmpty) return;
    final type = data[0];
    final body = Uint8List.sublistView(data, 1);
    if (type == 0x41 || type == 0x53 || type == 0x52) {
      // 'A': call audio; 'S': the same after a 16-bit sequence number;
      // 'R': sequence number, this frame, then the previous frame again.
      if (type == 0x41) {
        _countRx(null);
        _deliver(body);
        return;
      }
      if (body.length < 2) return;
      final missed = _countRx(body[0] | (body[1] << 8));
      if (missed < 0) return;
      final pcm = Uint8List.sublistView(body, 2);
      if (type == 0x52 && pcm.length.isEven) {
        final half = pcm.length ~/ 2;
        if (missed == 1) {
          // The one lost packet's audio came with this one.
          _rxFixed++;
          _deliver(Uint8List.sublistView(pcm, half));
        }
        _deliver(Uint8List.sublistView(pcm, 0, half));
      } else {
        _deliver(pcm);
      }
    } else if (type == 0x45) {
      // 'E': event.
      _lastEvent = DateTime.now();
      try {
        _onEvent(jsonDecode(utf8.decode(body)) as Map<String, Object?>);
      } on FormatException {
        // Ignore a broken event.
      }
    }
  }

  void _deliver(Uint8List pcm) =>
      onAudio?.call(audioRate == 8000 ? _upsample(pcm) : pcm);

  void _onEvent(Map<String, Object?> e) {
    switch (e['t']) {
      case 'status':
        final up = (e['up'] as num?)?.toInt();
        final reset = (e['reset'] as num?)?.toInt();
        if (up != null && (_lastUp == null || up < _lastUp!)) {
          // First status, or the board restarted: say why.
          final why = _resetLabel(reset);
          debugPrint(
            '[TrrnBoard] board ${e['fw']} up ${up}s, last reset reason $reset ($why), '
            'heap ${e['heap'] ?? '?'}',
          );
          if (_lastUp != null) {
            onLog?.call('البوردة عملت ريستارت ($why، بعد $_lastUp ث)');
          } else if (reset != null) {
            onLog?.call('البوردة ${e['fw'] ?? ''}: آخر تشغيل ($why)');
          }
        }
        _lastUp = up;
        firmware = '${e['fw'] ?? firmware}';
        wifi = '${e['wifi'] ?? wifi}';
        ip = '${e['ip'] ?? ip}';
        bluetooth = '${e['bt'] ?? bluetooth}';
        audioRate = (e['audio_rate'] as num?)?.toInt() ?? audioRate;
        wifiErr = (e['wifi_err'] as num?)?.toInt() ?? 0;
        if (e.containsKey('eco')) eco = e['eco'] == 1 || e['eco'] == true;
      case 'phone':
        final prevBt = bluetooth;
        bluetooth = e['state'] == 'connected' ? 'connected' : 'known';
        if (prevBt == 'connected' && bluetooth != 'connected') {
          onLog?.call('بلوتوث البوردة فصل (hfp=${e['hfp_state'] ?? '?'})');
        } else if (prevBt.isNotEmpty && prevBt != 'connected' && bluetooth == 'connected') {
          onLog?.call('بلوتوث البوردة رجع اتصل');
        }
      case 'audio':
        audioRate = (e['rate'] as num?)?.toInt() ?? 0;
      case 'reply':
        lastReply = '${e['text'] ?? ''}';
      case 'ota':
        onOta?.call(e);
        return;
      case 'scan':
        scanning = false;
        networks = [
          for (final n in (e['list'] as List?) ?? const [])
            if (n is Map && '${n['ssid'] ?? ''}'.isNotEmpty)
              (
                ssid: '${n['ssid']}',
                rssi: (n['rssi'] as num?)?.toInt() ?? 0,
                channel: (n['ch'] as num?)?.toInt() ?? 0,
              ),
        ];
      case 'stats':
        // The board's own counters, every 2 s during a call.
        debugPrint('[TrrnBoard] board ${jsonEncode(e)}');
        // We are sending the microphone but none of it arrives: start the
        // socket again (seen once on an incoming call).
        final rx = (e['rx'] as num?)?.toInt() ?? -1;
        if (rx == 0 && _txSinceStats > 40) {
          _rxZeroStreak++;
          if (_rxZeroStreak >= 2) {
            debugPrint('[TrrnBoard] board gets none of our audio: new socket');
            _rxZeroStreak = 0;
            _rebind();
          }
        } else {
          _rxZeroStreak = 0;
        }
        _txSinceStats = 0;
        return;
    }
    notifyListeners();
  }

  @override
  void command(String text) {
    if (!found && btPaired) {
      _btCommand(text);
      return;
    }
    _send(Uint8List.fromList([0x43, ...utf8.encode(text)]));
  }

  /// Sends 16 kHz microphone audio into the call (converted to the link's rate).
  void sendAudio(Uint8List pcm16k) {
    if (audioRate == 0) return;
    final now = _clock.elapsedMicroseconds;
    if (_lastTx != 0) {
      final gap = (now - _lastTx) ~/ 1000;
      if (gap > _txMaxGap) _txMaxGap = gap;
    }
    _lastTx = now;
    _txPkts++;
    _txSinceStats++;
    var pcm = audioRate == 8000 ? _downsample(pcm16k) : pcm16k;
    if (_firmwareAtLeast(1, 7)) {
      // Two 20 ms frames per packet: half the Wi-Fi packets for the board,
      // whose radio is shared with the Bluetooth call.
      final held = _held;
      if (held == null) {
        _held = Uint8List.fromList(pcm);
        return;
      }
      _held = null;
      pcm = Uint8List(held.length + pcm.length)
        ..setRange(0, held.length, held)
        ..setRange(held.length, held.length + pcm.length, pcm);
    }
    if (_boardHasRed) {
      // Each packet also carries the previous frame, so the board can fill
      // in a single lost packet.
      final seq = _txSeq++ & 0xffff;
      final prev = _prevTx ?? Uint8List(pcm.length);
      _prevTx = Uint8List.fromList(pcm);
      final out = Uint8List(3 + pcm.length + prev.length)
        ..[0] = 0x52
        ..[1] = seq & 0xff
        ..[2] = seq >> 8
        ..setRange(3, 3 + pcm.length, pcm);
      if (prev.length == pcm.length) {
        out.setRange(3 + pcm.length, out.length, prev);
      }
      _send(out);
      return;
    }
    if (!_boardHasSeq) {
      // Boards before 1.2.0 only know 'A' (no sequence number).
      _send(
        Uint8List(pcm.length + 1)
          ..[0] = 0x41
          ..setRange(1, pcm.length + 1, pcm),
      );
      return;
    }
    final seq = _txSeq++ & 0xffff;
    _send(
      Uint8List(pcm.length + 3)
        ..[0] = 0x53
        ..[1] = seq & 0xff
        ..[2] = seq >> 8
        ..setRange(3, pcm.length + 3, pcm),
    );
  }

  bool _firmwareAtLeast(int major, int minor) {
    final parts = firmware.split('.').map(int.tryParse).toList();
    if (parts.length < 2 || parts[0] == null || parts[1] == null) return false;
    return parts[0]! > major || (parts[0] == major && parts[1]! >= minor);
  }

  bool get _boardHasSeq => _firmwareAtLeast(1, 2);
  // 1.4 only: from 1.5 the board turns redundancy off (it costs Wi-Fi airtime).
  bool get _boardHasRed => firmware.startsWith('1.4.');
  Uint8List? _prevTx;
  Uint8List? _held;
  int _rxFixed = 0;
  int? _lastUp;

  // ---- counters, logged every 5 s during a call ([TrrnBoard] in logcat) ----

  final Stopwatch _clock = Stopwatch()..start();
  int _txSeq = 0;
  int _rxPkts = 0, _rxLost = 0, _rxLate = 0, _rxMaxGap = 0, _lastRx = 0;
  int _txPkts = 0, _txMaxGap = 0, _lastTx = 0;
  int? _nextSeq;
  Timer? _statsTimer;

  /// Counts a packet from the board; returns how many packets were missing
  /// just before it, or -1 for a late (out of order) one.
  int _countRx(int? seq) {
    final now = _clock.elapsedMicroseconds;
    if (_lastRx != 0) {
      final gap = (now - _lastRx) ~/ 1000;
      if (gap > _rxMaxGap) _rxMaxGap = gap;
    }
    _lastRx = now;
    _rxPkts++;
    _statsTimer ??= Timer.periodic(const Duration(seconds: 5), (_) => _logStats());
    if (seq == null) return 0;
    final expected = _nextSeq;
    var missed = 0;
    if (expected != null) {
      final diff = ((seq - expected + 0x8000) & 0xffff) - 0x8000;
      if (diff < -50) {
        // The board restarted (its numbering began again): follow it.
        debugPrint('[TrrnBoard] board sequence restarted ($expected -> $seq)');
        _nextSeq = (seq + 1) & 0xffff;
        return 0;
      }
      if (diff < 0) {
        _rxLate++;
        return -1;
      }
      _rxLost += diff;
      missed = diff;
    }
    _nextSeq = (seq + 1) & 0xffff;
    return missed;
  }

  void _logStats() {
    final lossPct = _rxPkts + _rxLost == 0
        ? 0
        : (100 * _rxLost / (_rxPkts + _rxLost)).toStringAsFixed(1);
    debugPrint(
      '[TrrnBoard] 5s: from board $_rxPkts pkts, lost $_rxLost ($lossPct%), '
      'filled in $_rxFixed, late $_rxLate, max gap ${_rxMaxGap}ms; to board (mic) $_txPkts pkts, '
      'max gap ${_txMaxGap}ms, send failed $_txFail; rate $audioRate, '
      'board ${address?.address}:$port',
    );
    if (_rxPkts == 0 && _txPkts == 0) {
      _statsTimer?.cancel();
      _statsTimer = null;
      _nextSeq = null;
      _lastRx = _lastTx = 0;
    }
    _rxPkts = _rxLost = _rxLate = _rxMaxGap = _txPkts = _txMaxGap = 0;
    _rxFixed = 0;
    _txFail = 0;
  }

  void _send(Uint8List data) {
    if (usb == 'open') {
      _usbMethods.invokeMethod('send', {'data': data});
      if (cableUp) return;
    }
    final to = address;
    if (to == null || _sock == null) return;
    if (_sock!.send(data, to, port) == 0) _txFail++;
  }

  int _txFail = 0;
  int _txSinceStats = 0;
  int _rxZeroStreak = 0;

  Future<void> _rebind() async {
    final old = _sock;
    try {
      final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      markVoice(sock);
      sock.listen((e) {
        if (e != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = sock.receive()) != null) {
          _onPacket(d!);
        }
      });
      _sock = sock;
      old?.close();
      _send(Uint8List.fromList([0x48]));
    } on SocketException catch (e) {
      debugPrint('board link: $e');
    }
  }

  static String _resetLabel(int? code) => switch (code) {
    1 => 'توصيل كهربا',
    3 => 'سوفت وير',
    4 => 'كرَاش/Panic',
    5 || 6 || 7 => 'واتش دوج',
    9 => 'ضعف كهربا/Brownout',
    14 => 'تذبذب كهربا',
    null => 'غير معروف',
    _ => 'كود $code',
  };

  /// 8 kHz -> 16 kHz: each sample twice (good enough for telephone audio).
  static Uint8List _upsample(Uint8List pcm) {
    final out = Uint8List(pcm.length * 2);
    for (var i = 0; i + 1 < pcm.length; i += 2) {
      out[i * 2] = pcm[i];
      out[i * 2 + 1] = pcm[i + 1];
      out[i * 2 + 2] = pcm[i];
      out[i * 2 + 3] = pcm[i + 1];
    }
    return out;
  }

  /// 16 kHz -> 8 kHz: every other sample.
  static Uint8List _downsample(Uint8List pcm) {
    final out = Uint8List(pcm.length ~/ 2);
    for (var i = 0, o = 0; i + 3 < pcm.length; i += 4, o += 2) {
      out[o] = pcm[i];
      out[o + 1] = pcm[i + 1];
    }
    return out;
  }
}
