import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

/// Call audio between the two phones over UDP, beside the WebSocket (which
/// keeps carrying everything else). TCP waits for every lost packet before
/// delivering the next ones, so on Wi-Fi audio arrived in bursts; with UDP a
/// lost frame is just one gap that the jitter buffer covers.
///
/// Packet: 'V', direction (1 byte), sequence (4 bytes LE), payload, tag
/// (8 bytes). The payload is encrypted with a keystream and the whole packet
/// signed, both from a key derived from the pairing PIN, so only the paired
/// phone can send or read call audio.
///
/// Directions: 1 SIM phone -> carried phone (the other person), 2 carried
/// phone -> SIM phone (microphone), 3 carried phone hello (every second, so
/// the SIM phone knows where to send), 4 SIM phone hello reply.
class VoiceCipher {
  VoiceCipher(String pin)
    : _key = sha256.convert(utf8.encode('trrn-voice|$pin')).bytes;

  final List<int> _key;
  static const _tagBytes = 8;
  static const _header = 6;

  Uint8List seal(int direction, int seq, Uint8List payload) {
    final out = Uint8List(_header + payload.length + _tagBytes);
    out[0] = 0x56;
    out[1] = direction;
    out.buffer.asByteData().setUint32(2, seq, Endian.little);
    final ks = _keystream(direction, seq, payload.length);
    for (var i = 0; i < payload.length; i++) {
      out[_header + i] = payload[i] ^ ks[i];
    }
    final tag = Hmac(
      sha256,
      _key,
    ).convert(Uint8List.sublistView(out, 0, _header + payload.length)).bytes;
    out.setRange(out.length - _tagBytes, out.length, tag);
    return out;
  }

  /// (direction, sequence, payload), or null for a packet not from the
  /// paired phone.
  (int, int, Uint8List)? open(Uint8List packet) {
    if (packet.length < _header + _tagBytes || packet[0] != 0x56) return null;
    final body = packet.length - _tagBytes;
    final tag = Hmac(
      sha256,
      _key,
    ).convert(Uint8List.sublistView(packet, 0, body)).bytes;
    var diff = 0;
    for (var i = 0; i < _tagBytes; i++) {
      diff |= tag[i] ^ packet[body + i];
    }
    if (diff != 0) return null;
    final direction = packet[1];
    final seq = packet.buffer.asByteData(packet.offsetInBytes).getUint32(
      2,
      Endian.little,
    );
    final n = body - _header;
    final ks = _keystream(direction, seq, n);
    final payload = Uint8List(n);
    for (var i = 0; i < n; i++) {
      payload[i] = packet[_header + i] ^ ks[i];
    }
    return (direction, seq, payload);
  }

  /// HMAC-SHA256 in counter mode over (direction, sequence, block).
  Uint8List _keystream(int direction, int seq, int length) {
    final out = Uint8List((length + 31) ~/ 32 * 32);
    final hmac = Hmac(sha256, _key);
    final input = Uint8List(7);
    input[0] = direction;
    input.buffer.asByteData().setUint32(1, seq, Endian.little);
    for (var block = 0; block * 32 < length; block++) {
      input.buffer.asByteData().setUint16(5, block, Endian.little);
      out.setRange(block * 32, block * 32 + 32, hmac.convert(input).bytes);
    }
    return out;
  }
}

/// Counters for one direction, logged every 5 s during a call.
class VoiceCounters {
  VoiceCounters(this.label);
  final String label;
  final _clock = Stopwatch()..start();
  int packets = 0, lost = 0, late = 0, maxGapMs = 0, sent = 0;
  int _last = 0;
  int? _next;

  /// Counts an arriving frame; false when it is older than one already played.
  bool arrived(int seq) {
    final now = _clock.elapsedMilliseconds;
    if (_last != 0 && now - _last > maxGapMs) maxGapMs = now - _last;
    _last = now;
    packets++;
    final next = _next;
    if (next != null) {
      final d = seq - next;
      if (d < -50) {
        // The other side started again (new socket or restart): follow it.
        _next = seq + 1;
        return true;
      }
      if (d < 0) {
        late++;
        return false;
      }
      if (d < 1000) lost += d;
    }
    _next = seq + 1;
    return true;
  }

  String take() {
    final total = packets + lost;
    final pct = total == 0 ? '0' : (100 * lost / total).toStringAsFixed(1);
    final s =
        '$label: in $packets, lost $lost ($pct%), late $late, max gap ${maxGapMs}ms, out $sent';
    packets = lost = late = maxGapMs = sent = 0;
    return s;
  }

  void reset() {
    _next = null;
    _last = 0;
  }
}

/// Marks a socket's packets as voice so Wi-Fi sends them in its voice queue
/// (DSCP EF on Android; the voice service type on iOS). Best effort.
void markVoice(RawDatagramSocket socket) {
  try {
    if (Platform.isIOS) {
      // SOL_SOCKET, SO_NET_SERVICE_TYPE, NET_SERVICE_TYPE_VO.
      socket.setRawOption(RawSocketOption.fromInt(0xffff, 0x1116, 4));
    } else {
      // IPPROTO_IP, IP_TOS, DSCP EF.
      socket.setRawOption(RawSocketOption.fromInt(0, 1, 0xB8));
    }
  } catch (e) {
    debugPrint('[TrrnVoiceUdp] voice marking unavailable: $e');
  }
}
