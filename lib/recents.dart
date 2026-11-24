import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'protocol.dart';

/// Consecutive calls with the same number and the same missed/not-missed
/// kind, shown as one row like the iPhone's Recents.
class RecentGroup {
  RecentGroup(this.calls);

  /// Newest first.
  final List<CallEntry> calls;

  CallEntry get latest => calls.first;
  String get number => latest.number;
  bool get missed => latest.missed;
  int get count => calls.length;
  List<int> get ids => [for (final c in calls) c.id];
}

/// The SIM phone's call log on the phone the user carries: cached for
/// offline use, with rows the user hid here and the missed calls not yet seen.
class RecentsBook {
  static const _listKey = 'recents';
  static const _hiddenKey = 'recents_hidden';
  static const _seenKey = 'recents_seen_ms';

  List<CallEntry> _all = [];
  Set<int> _hidden = {};
  int _seenMs = 0;
  List<RecentGroup>? _groups;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final raw = prefs.getString(_listKey);
      if (raw != null) {
        _all = [for (final c in jsonDecode(raw) as List) CallEntry.fromJson(c)];
      }
    } on FormatException {
      _all = [];
    }
    _hidden = {
      for (final id in prefs.getStringList(_hiddenKey) ?? const <String>[])
        int.tryParse(id) ?? -1,
    };
    _seenMs = prefs.getInt(_seenKey) ?? 0;
    _groups = null;
  }

  Future<void> set(List<Object?> list) async {
    _all = [for (final c in list) CallEntry.fromJson(c)];
    _groups = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _listKey,
      jsonEncode([for (final c in _all) c.toJson()]),
    );
  }

  /// Hides calls on this phone only; the SIM phone's log is not touched.
  Future<void> hide(Iterable<int> ids) async {
    _hidden.addAll(ids);
    _groups = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_hiddenKey, [for (final id in _hidden) '$id']);
  }

  /// Rows to show, newest first.
  List<RecentGroup> get groups => _groups ??= _group();

  List<RecentGroup> _group() {
    final out = <RecentGroup>[];
    for (final c in _all) {
      if (_hidden.contains(c.id)) continue;
      final last = out.isEmpty ? null : out.last;
      if (last != null &&
          numberKey(last.number) == numberKey(c.number) &&
          last.missed == c.missed) {
        last.calls.add(c);
      } else {
        out.add(RecentGroup([c]));
      }
    }
    return out;
  }

  /// Missed calls since the Recents tab was last opened.
  int get unseenMissed => _all
      .where(
        (c) =>
            c.missed &&
            !_hidden.contains(c.id) &&
            c.time.millisecondsSinceEpoch > _seenMs,
      )
      .length;

  Future<void> markSeen() async {
    if (_all.isEmpty) return;
    final newest = _all
        .map((c) => c.time.millisecondsSinceEpoch)
        .reduce((a, b) => a > b ? a : b);
    if (newest <= _seenMs) return;
    _seenMs = newest;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_seenKey, _seenMs);
  }
}
