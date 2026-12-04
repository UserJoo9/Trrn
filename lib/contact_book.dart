import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'protocol.dart';

/// Names for phone numbers on the phone the user carries.
///
/// The name shown for a number is, in order: the contact saved on this
/// phone, the contact saved on the SIM phone, or the number itself.
/// Numbers match on their last 10 digits (see [numberKey]).
class ContactBook {
  static const _channel = MethodChannel('trrn/contacts');
  static const _phoneKey = 'phone_contacts';
  static const _hostKey = 'host_contacts';

  List<Contact> phone = [];
  List<Contact> host = [];
  final Map<String, String> _phoneNames = {};
  final Map<String, String> _hostNames = {};

  /// Loads the cached lists, then refreshes this phone's contacts (iOS asks
  /// for access the first time; Android returns them once READ_CONTACTS is granted).
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    phone = _decode(prefs.getString(_phoneKey));
    host = _decode(prefs.getString(_hostKey));
    _index();
    if (!Platform.isIOS && !Platform.isAndroid) return;
    try {
      final list = await _channel.invokeListMethod<Object?>('list');
      if (list == null) return;
      phone = [for (final c in list) Contact.fromJson(c)];
      await prefs.setString(_phoneKey, _encode(phone));
      _index();
    } on PlatformException {
      // No access: keep whatever was cached.
    }
  }

  /// Stores the SIM phone's contacts, sent over the link.
  Future<void> setHost(List<Object?> list) async {
    host = [for (final c in list) Contact.fromJson(c)];
    _index();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_hostKey, _encode(host));
  }

  String nameFor(String number) {
    if (number.isEmpty) return '';
    final key = numberKey(number);
    return _phoneNames[key] ?? _hostNames[key] ?? number;
  }

  /// Every contact from both phones, one entry per name, each number once.
  /// Names follow [nameFor], so a number saved on both phones is listed under
  /// this phone's name.
  List<Contact> merged() => _merged ??= _merge();
  List<Contact>? _merged;

  List<Contact> _merge() {
    final byName = <String, Map<String, String>>{};
    for (final c in [...phone, ...host]) {
      for (final n in c.numbers) {
        final key = numberKey(n);
        if (key.isEmpty) continue;
        final name = nameFor(n);
        byName.putIfAbsent(name, () => {}).putIfAbsent(key, () => n);
      }
    }
    final list = [
      for (final e in byName.entries) Contact(e.key, e.value.values.toList()),
    ];
    list.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  void _index() {
    _merged = null;
    _fill(_phoneNames, phone);
    _fill(_hostNames, host);
  }

  static void _fill(Map<String, String> names, List<Contact> contacts) {
    names.clear();
    for (final c in contacts) {
      if (c.name.isEmpty) continue;
      for (final n in c.numbers) {
        final key = numberKey(n);
        if (key.isNotEmpty) names.putIfAbsent(key, () => c.name);
      }
    }
  }

  static List<Contact> _decode(String? json) {
    if (json == null) return [];
    try {
      return [for (final c in jsonDecode(json) as List) Contact.fromJson(c)];
    } on FormatException {
      return [];
    }
  }

  static String _encode(List<Contact> list) =>
      jsonEncode([for (final c in list) c.toJson()]);
}
