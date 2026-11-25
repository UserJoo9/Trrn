import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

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

  /// The last text reply to a command ("OK", "ERR ...").
  String lastReply = '';

  /// Call audio from the board, always converted to 16 kHz.
  void Function(Uint8List pcm16k)? onAudio;

  bool get found {
    final seen = _lastBeacon ?? _lastEvent;
    return seen != null && DateTime.now().difference(seen).inSeconds < 10;
  }

  bool get callLinkReady => found && bluetooth == 'connected';

  Future<void> start() async {
    if (_sock != null) return;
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
      // Hello keeps the board sending its audio here; STATUS now and then.
      _send(Uint8List.fromList([0x48]));
      if (tick++ % 5 == 0) command('STATUS');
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
    if (d.data.isEmpty) return;
    final type = d.data[0];
    final body = Uint8List.sublistView(d.data, 1);
    if (type == 0x41) {
      // 'A': call audio.
      onAudio?.call(audioRate == 8000 ? _upsample(body) : body);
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

  void _onEvent(Map<String, Object?> e) {
    switch (e['t']) {
      case 'status':
        firmware = '${e['fw'] ?? firmware}';
        wifi = '${e['wifi'] ?? wifi}';
        ip = '${e['ip'] ?? ip}';
        bluetooth = '${e['bt'] ?? bluetooth}';
        audioRate = (e['audio_rate'] as num?)?.toInt() ?? audioRate;
      case 'phone':
        bluetooth = e['state'] == 'connected' ? 'connected' : 'known';
      case 'audio':
        audioRate = (e['rate'] as num?)?.toInt() ?? 0;
      case 'reply':
        lastReply = '${e['text'] ?? ''}';
    }
    notifyListeners();
  }

  @override
  void command(String text) {
    _send(Uint8List.fromList([0x43, ...utf8.encode(text)]));
  }

  /// Sends 16 kHz microphone audio into the call (converted to the link's rate).
  void sendAudio(Uint8List pcm16k) {
    if (audioRate == 0) return;
    final pcm = audioRate == 8000 ? _downsample(pcm16k) : pcm16k;
    _send(
      Uint8List(pcm.length + 1)
        ..[0] = 0x41
        ..setRange(1, pcm.length + 1, pcm),
    );
  }

  void _send(Uint8List data) {
    final to = address;
    if (to == null || _sock == null) return;
    _sock!.send(data, to, port);
  }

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
