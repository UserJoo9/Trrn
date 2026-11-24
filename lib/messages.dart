import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'protocol.dart';

/// A conversation on the SIM phone: its last message and unread count.
class SmsThread {
  const SmsThread({
    required this.threadId,
    required this.address,
    required this.body,
    required this.time,
    required this.outgoing,
    required this.unread,
    required this.subId,
  });

  factory SmsThread.fromJson(Object? json) {
    final map = json is Map ? json : const {};
    return SmsThread(
      threadId: (map['threadId'] as num?)?.toInt() ?? -1,
      address: '${map['address'] ?? ''}',
      body: '${map['body'] ?? ''}',
      time: DateTime.fromMillisecondsSinceEpoch(
        (map['ts'] as num?)?.toInt() ?? 0,
      ),
      outgoing: map['outgoing'] == true,
      unread: (map['unread'] as num?)?.toInt() ?? 0,
      subId: (map['subId'] as num?)?.toInt() ?? -1,
    );
  }

  final int threadId;
  final String address;
  final String body;
  final DateTime time;
  final bool outgoing;

  /// Unread on the SIM phone (this app cannot mark them read there).
  final int unread;
  final int subId;

  Map<String, Object?> toJson() => {
    'threadId': threadId,
    'address': address,
    'body': body,
    'ts': time.millisecondsSinceEpoch,
    'outgoing': outgoing,
    'unread': unread,
    'subId': subId,
  };
}

/// One SMS in a conversation. Messages being sent from this phone have a
/// [ref] and no [id] until the SIM phone's SMS database has them.
class Sms {
  const Sms({
    required this.id,
    required this.threadId,
    required this.address,
    required this.body,
    required this.time,
    required this.outgoing,
    required this.status,
    required this.subId,
    this.ref = '',
    this.error = '',
  });

  factory Sms.fromJson(Object? json) {
    final map = json is Map ? json : const {};
    return Sms(
      id: (map['id'] as num?)?.toInt() ?? -1,
      threadId: (map['threadId'] as num?)?.toInt() ?? -1,
      address: '${map['address'] ?? ''}',
      body: '${map['body'] ?? ''}',
      time: DateTime.fromMillisecondsSinceEpoch(
        (map['ts'] as num?)?.toInt() ?? 0,
      ),
      outgoing: map['outgoing'] == true,
      status: '${map['status'] ?? 'sent'}',
      subId: (map['subId'] as num?)?.toInt() ?? -1,
      ref: '${map['ref'] ?? ''}',
      error: '${map['error'] ?? ''}',
    );
  }

  final int id;
  final int threadId;
  final String address;
  final String body;
  final DateTime time;
  final bool outgoing;

  /// sending, sent or failed (outgoing only).
  final String status;
  final int subId;
  final String ref;

  /// Why sending failed, from the SIM phone.
  final String error;

  /// Identifies the message in a conversation, sent or pending.
  String get key => id >= 0 ? 'id$id' : 'ref$ref';

  Sms copyWith({String? status, String? error}) => Sms(
    id: id,
    threadId: threadId,
    address: address,
    body: body,
    time: time,
    outgoing: outgoing,
    status: status ?? this.status,
    subId: subId,
    ref: ref,
    error: error ?? this.error,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'threadId': threadId,
    'address': address,
    'body': body,
    'ts': time.millisecondsSinceEpoch,
    'outgoing': outgoing,
    'status': status,
    'subId': subId,
    'ref': ref,
    'error': error,
  };
}

/// The SIM phone's SMS on the phone the user carries: the conversation list
/// and opened conversations (cached for offline use), messages being sent
/// from here, and what was read or hidden here.
class MessagesBook {
  static const _threadsKey = 'sms_threads';
  static const _readKey = 'sms_read';
  static const _hiddenKey = 'sms_hidden';
  static String _threadKey(int id) => 'sms_thread_$id';

  List<SmsThread> _threads = [];
  final Map<int, List<Sms>> _messages = {};
  final Map<int, bool> _more = {};
  final List<Sms> _pending = [];
  Map<String, int> _readAt = {};
  Map<String, int> _hiddenAt = {};
  List<SmsThread>? _visible;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _threads = _decodeList(prefs.getString(_threadsKey), SmsThread.fromJson);
    _readAt = _decodeMap(prefs.getString(_readKey));
    _hiddenAt = _decodeMap(prefs.getString(_hiddenKey));
    _visible = null;
  }

  /// Conversations to show, newest first, without hidden ones (a hidden one
  /// comes back when a newer message arrives).
  List<SmsThread> get threads => _visible ??= [
    for (final t in _threads)
      if (t.time.millisecondsSinceEpoch > (_hiddenAt['${t.threadId}'] ?? 0)) t,
  ];

  bool isUnread(SmsThread t) =>
      t.unread > 0 &&
      !t.outgoing &&
      t.time.millisecondsSinceEpoch > (_readAt['${t.threadId}'] ?? 0);

  int get unreadCount => threads.where(isUnread).length;

  SmsThread? threadFor(String address) {
    final key = numberKey(address);
    if (key.isEmpty) return null;
    for (final t in _threads) {
      if (numberKey(t.address) == key) return t;
    }
    return null;
  }

  Future<void> setThreads(List<Object?> list) async {
    _threads = [for (final t in list) SmsThread.fromJson(t)];
    _visible = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _threadsKey,
      jsonEncode([for (final t in _threads) t.toJson()]),
    );
  }

  /// Messages of one conversation, oldest first, with this phone's pending
  /// sends at the end.
  List<Sms> messagesFor(int threadId, String address) {
    final key = numberKey(address);
    final stored = threadId >= 0 ? (_messages[threadId] ?? const []) : const [];
    return [
      ...stored.reversed,
      for (final p in _pending)
        if (numberKey(p.address) == key) p,
    ];
  }

  bool hasMore(int threadId) => _more[threadId] ?? false;

  DateTime? oldest(int threadId) {
    final list = _messages[threadId];
    return list == null || list.isEmpty ? null : list.last.time;
  }

  Future<void> loadCached(int threadId) async {
    if (threadId < 0 || _messages.containsKey(threadId)) return;
    final prefs = await SharedPreferences.getInstance();
    final cached = _decodeList(
      prefs.getString(_threadKey(threadId)),
      Sms.fromJson,
    );
    if (cached.isNotEmpty) _messages[threadId] = cached;
  }

  /// Stores a page of messages (newest first). Without [before] it is the
  /// newest page; older pages already loaded are kept.
  Future<void> setThread(int threadId, int? before, List<Object?> list) async {
    if (threadId < 0) return;
    final page = [for (final m in list) Sms.fromJson(m)];
    final current = _messages[threadId] ?? [];
    if (before == null) {
      final oldestNew = page.isEmpty ? null : page.last.time;
      _messages[threadId] = [
        ...page,
        if (oldestNew != null)
          for (final m in current)
            if (m.time.isBefore(oldestNew)) m,
      ];
    } else {
      _messages[threadId] = [...current, ...page];
    }
    _more[threadId] = page.length >= 100;
    // Drop sends that are now in the SIM phone's database.
    final stored = _messages[threadId]!;
    _pending.removeWhere(
      (p) =>
          p.status != 'failed' &&
          stored.any(
            (m) =>
                m.outgoing &&
                m.body == p.body &&
                numberKey(m.address) == numberKey(p.address) &&
                m.time.isAfter(p.time.subtract(const Duration(minutes: 2))),
          ),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _threadKey(threadId),
      jsonEncode([for (final m in stored.take(100)) m.toJson()]),
    );
  }

  void addPending(Sms sms) => _pending.add(sms);

  Sms? pending(String ref) => _pending.where((p) => p.ref == ref).firstOrNull;

  void setStatus(String ref, String status, {String error = ''}) {
    final i = _pending.indexWhere((p) => p.ref == ref);
    if (i >= 0) {
      _pending[i] = _pending[i].copyWith(status: status, error: error);
    }
  }

  void removePending(String ref) => _pending.removeWhere((p) => p.ref == ref);

  Future<void> markRead(int threadId) async {
    _readAt['$threadId'] = DateTime.now().millisecondsSinceEpoch;
    _visible = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_readKey, jsonEncode(_readAt));
  }

  /// Hides a conversation here only; the SIM phone keeps it.
  Future<void> hide(int threadId) async {
    _hiddenAt['$threadId'] = DateTime.now().millisecondsSinceEpoch;
    _visible = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_hiddenKey, jsonEncode(_hiddenAt));
  }

  static List<T> _decodeList<T>(String? raw, T Function(Object?) parse) {
    if (raw == null) return [];
    try {
      return [for (final x in jsonDecode(raw) as List) parse(x)];
    } on FormatException {
      return [];
    }
  }

  static Map<String, int> _decodeMap(String? raw) {
    if (raw == null) return {};
    try {
      return {
        for (final e in (jsonDecode(raw) as Map).entries)
          '${e.key}': (e.value as num).toInt(),
      };
    } on FormatException {
      return {};
    }
  }
}

/// A one-time code in a message (4 to 8 digits next to a word like "code"),
/// or null.
String? otpIn(String body) {
  final hasHint = RegExp(
    r'code|otp|pin|password|verif|كود|رمز|الرمز|كلمة السر|التحقق',
    caseSensitive: false,
  ).hasMatch(body);
  if (!hasHint) return null;
  return RegExp(r'(?<!\d)\d{4,8}(?!\d)').firstMatch(body)?.group(0);
}
