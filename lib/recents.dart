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
/// offline use, with the calls the user deleted here and the missed calls not
/// yet seen.
///
/// A deleted call is hidden here at once and kept in [deleted] until the SIM
/// phone's log no longer has it: the client asks the SIM phone to delete it
/// whenever the log arrives, so it goes from every paired phone even if the
/// SIM phone was out of reach when the user swiped.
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
    // Calls gone from the SIM phone's log need no more hiding.
    final present = {for (final c in _all) c.id};
    final pruned = _hidden.length;
    _hidden.retainWhere(present.contains);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _listKey,
      jsonEncode([for (final c in _all) c.toJson()]),
    );
    if (_hidden.length != pruned) await _saveHidden(prefs);
  }

  /// Hides calls here at once; the SIM phone is asked to delete them too.
  Future<void> hide(Iterable<int> ids) async {
    _hidden.addAll(ids);
    _groups = null;
    await _saveHidden(await SharedPreferences.getInstance());
  }

  /// Shows hidden calls again (undo of [hide]).
  Future<void> unhide(Iterable<int> ids) async {
    _hidden.removeAll(ids);
    _groups = null;
    await _saveHidden(await SharedPreferences.getInstance());
  }

  Future<void> _saveHidden(SharedPreferences prefs) =>
      prefs.setStringList(_hiddenKey, [for (final id in _hidden) '$id']);

  /// Calls the user deleted that the SIM phone's log still has.
  Set<int> get deleted => {..._hidden};

  /// The newest outgoing call still shown, for redial.
  CallEntry? get lastDialedCall {
    for (final c in _all) {
      if (c.type == 'outgoing' &&
          !_hidden.contains(c.id) &&
          c.number.trim().isNotEmpty) {
        return c;
      }
    }
    return null;
  }

  /// The number of [lastDialedCall], or empty.
  String get lastDialed => lastDialedCall?.number ?? '';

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
