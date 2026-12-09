import 'dart:convert';

/// Wire protocol between the host (SIM phone) and the client (the phone
/// the user carries). One JSON object per WebSocket text frame, keyed by `t`.
class TrrnProtocol {
  static const int port = 47800;

  /// UDP port for call audio (voice_udp.dart).
  static const int voicePort = 47804;
  static const String serviceType = '_trrn._tcp';
  static const int version = 1;

  // Client -> host
  static const String hello = 'hello'; // {pin, device, v}
  static const String answer = 'answer';
  static const String hangUp = 'hang_up';
  static const String dial = 'dial'; // {number, subId?}
  // {code, subId?}: run a USSD code such as *100# on the SIM phone.
  static const String ussd = 'ussd';
  static const String sendSms = 'send_sms'; // {to, body, subId?, ref?}
  static const String speaker = 'speaker'; // {on}
  static const String contactsGet = 'contacts_get';
  static const String recentsGet = 'recents_get';
  // {ids}: delete these calls from the SIM phone's call log.
  static const String recentsDelete = 'recents_delete';
  static const String simSettings = 'sim_settings'; // {settings}
  static const String threadsGet = 'threads_get';
  static const String audioSettings = 'audio_settings'; // {method}
  static const String dtmf = 'dtmf'; // {digit}
  static const String unpair = 'unpair'; // the client forgets this host
  static const String mute = 'mute'; // {on}
  static const String hold = 'hold'; // {on}
  // {threadId, address, before?}: 100 messages older than before (ms).
  static const String threadGet = 'thread_get';

  // Host -> client
  static const String welcome = 'welcome'; // {host, battery, call, number}
  static const String denied = 'denied'; // {reason}
  // {state: ringing|active|idle, number, subId}
  static const String call = 'call';
  static const String sms = 'sms'; // {from, body, ts, subId}
  static const String status = 'status'; // {battery}
  static const String result = 'result'; // {cmd, ok, error?}
  static const String contacts = 'contacts'; // {list: [{name, numbers}]}
  // {list: [{id, number, name, type: incoming|outgoing|missed|rejected, ts, duration}]}
  static const String recents = 'recents';
  static const String sims = 'sims'; // {list: [Sim], settings: SimSettings}
  // {list: [{threadId, address, body, ts, outgoing, unread, subId}]}
  static const String threads = 'threads';
  // {threadId, address, before, list: [{id, threadId, address, body, ts, outgoing, status, subId}]}
  static const String thread = 'thread';
  static const String smsStatus = 'sms_status'; // {ref, status: sent|failed}
  // {code, ok, response?, error?}: the network's answer to a USSD code.
  static const String ussdResult = 'ussd_result';
  // {method: root|board, root, streaming, uplink}
  static const String audio = 'audio';
  // {available, muted, held, canHold}: in-call controls on the SIM phone
  static const String controls = 'controls';

  // Binary WebSocket frames carry call audio: one type byte, then 16 kHz
  // mono PCM16 (20 ms = 640 bytes).
  static const int audioDownlink = 1; // host -> client: the other person
  static const int audioUplink = 2; // client -> host: this phone's microphone
  static const int audioSampleRate = 16000;

  static String encode(String type, [Map<String, Object?> fields = const {}]) =>
      jsonEncode({'t': type, ...fields});

  static Map<String, Object?>? decode(Object? frame) {
    if (frame is! String) return null;
    try {
      final value = jsonDecode(frame);
      return value is Map<String, Object?> && value['t'] is String
          ? value
          : null;
    } on FormatException {
      return null;
    }
  }
}

/// An SMS shown in the client's inbox.
class SmsMessage {
  SmsMessage({
    required this.from,
    required this.body,
    required this.time,
    this.outgoing = false,
    this.subId = -1,
  });

  final String from;
  final String body;
  final DateTime time;
  final bool outgoing;
  final int subId;
}

/// A contact from the SIM phone or this phone's address book.
class Contact {
  const Contact(this.name, this.numbers);

  factory Contact.fromJson(Object? json) {
    final map = json is Map ? json : const {};
    return Contact('${map['name'] ?? ''}', [
      for (final n in (map['numbers'] as List?) ?? const []) '$n',
    ]);
  }

  final String name;
  final List<String> numbers;

  Map<String, Object?> toJson() => {'name': name, 'numbers': numbers};
}

/// A call from the SIM phone's call log.
class CallEntry {
  const CallEntry({
    required this.id,
    required this.number,
    required this.name,
    required this.type,
    required this.time,
    required this.duration,
    this.subId = -1,
  });

  factory CallEntry.fromJson(Object? json) {
    final map = json is Map ? json : const {};
    return CallEntry(
      id: (map['id'] as num?)?.toInt() ?? 0,
      number: '${map['number'] ?? ''}',
      name: '${map['name'] ?? ''}',
      type: '${map['type'] ?? 'incoming'}',
      time: DateTime.fromMillisecondsSinceEpoch(
        (map['ts'] as num?)?.toInt() ?? 0,
      ),
      duration: (map['duration'] as num?)?.toInt() ?? 0,
      subId: (map['subId'] as num?)?.toInt() ?? -1,
    );
  }

  final int id;
  final String number;

  /// The name the SIM phone's call log stored, if any.
  final String name;

  /// incoming, outgoing, missed or rejected.
  final String type;
  final DateTime time;

  /// Seconds.
  final int duration;

  /// The SIM it was on, or -1 when unknown.
  final int subId;

  bool get missed => type == 'missed';

  Map<String, Object?> toJson() => {
    'id': id,
    'number': number,
    'name': name,
    'type': type,
    'ts': time.millisecondsSinceEpoch,
    'duration': duration,
    'subId': subId,
  };
}

/// Whether [number] is a USSD code (like *100# or #123#) rather than a
/// number to call: starts with * or #, ends with #, and holds only digits,
/// * and #. Codes with a comma or plus (pause, international) are calls.
bool isUssdCode(String number) {
  final n = number.trim();
  return n.length >= 3 && RegExp(r'^[*#][0-9*#]*#$').hasMatch(n);
}

/// The key two phone numbers are matched on: the last 10 digits, so
/// +20 1xx... and 01xx... (Egypt) are the same number.
String numberKey(String number) {
  final digits = number.replaceAll(RegExp(r'\D'), '');
  return digits.length > 10 ? digits.substring(digits.length - 10) : digits;
}
