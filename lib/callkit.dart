import 'dart:io';

import 'package:flutter/services.dart';

/// The iPhone's own call screen (CallKit) for calls on the SIM phone.
/// See CallKitController in ios/Runner/AppDelegate.swift.
///
/// Only used on iOS; on Android the app shows its own call screen.
class CallKit {
  CallKit({
    required this.onAnswer,
    required this.onEnd,
    required this.onMute,
    required this.onHold,
    required this.onDtmf,
  }) {
    if (!enabled) return;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'answer':
          onAnswer();
        case 'end':
          onEnd();
        case 'mute':
          onMute(call.arguments == true);
        case 'hold':
          onHold(call.arguments == true);
        case 'dtmf':
          onDtmf('${call.arguments}');
      }
    });
  }

  static const _channel = MethodChannel('trrn/callkit');
  static bool get enabled => Platform.isIOS;

  /// The user answered in the CallKit screen.
  final void Function() onAnswer;

  /// The user declined or hung up in the CallKit screen.
  final void Function() onEnd;

  /// Mute, hold or a keypad tone from the system call screen.
  final void Function(bool) onMute;
  final void Function(bool) onHold;
  final void Function(String) onDtmf;

  /// Keeps the system call screen's mute button in step.
  Future<void> setMuted(bool on) => _invoke('setMuted', {'on': on});

  Future<void> incoming(String number, String name) =>
      _invoke('incoming', {'number': number, 'name': name});

  Future<void> outgoing(String number, String name) =>
      _invoke('outgoing', {'number': number, 'name': name});

  /// The SIM phone's call went off-hook.
  Future<void> active() => _invoke('active');

  /// The SIM phone's call ended.
  Future<void> ended() => _invoke('ended');

  Future<void> _invoke(String method, [Map<String, Object?>? args]) async {
    if (!enabled) return;
    try {
      await _channel.invokeMethod(method, args);
    } on PlatformException {
      // CallKit refused (for example a call is already showing).
    }
  }
}
