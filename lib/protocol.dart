import 'dart:convert';

/// Wire protocol between the host (SIM phone) and the client (the phone
/// the user carries). One JSON object per WebSocket text frame, keyed by `t`.
class TrrnProtocol {
  static const int port = 47800;
  static const String serviceType = '_trrn._tcp';
  static const int version = 1;

  // Client -> host
  static const String hello = 'hello'; // {pin, device, v}
  static const String answer = 'answer';
  static const String hangUp = 'hang_up';
  static const String dial = 'dial'; // {number}
  static const String sendSms = 'send_sms'; // {to, body}
  static const String speaker = 'speaker'; // {on}

  // Host -> client
  static const String welcome = 'welcome'; // {host, battery}
  static const String denied = 'denied'; // {reason}
  static const String call = 'call'; // {state: ringing|active|idle, number}
  static const String sms = 'sms'; // {from, body, ts}
  static const String status = 'status'; // {battery}
  static const String result = 'result'; // {cmd, ok, error?}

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
  });

  final String from;
  final String body;
  final DateTime time;
  final bool outgoing;
}
