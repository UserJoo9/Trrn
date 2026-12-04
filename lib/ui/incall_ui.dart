import 'package:flutter/services.dart';

import '../client_service.dart';
import 'glass.dart';

/// Keeps the native in-call screen (InCallView in ios/Runner/AppDelegate.swift)
/// in step with the SIM phone's call on the iPhone.
class NativeInCall {
  NativeInCall(this.client) {
    if (!useNativeGlass) return;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'mute':
          client.setMute(call.arguments == true);
        case 'hold':
          client.setHold(call.arguments == true);
        case 'dtmf':
          client.sendDtmf('${call.arguments}');
        case 'record':
          client.toggleRecording();
        case 'end':
          client.hangUp();
      }
    });
    client.addListener(_sync);
  }

  static const _channel = MethodChannel('trrn/incall');
  final ClientService client;
  bool _shown = false;

  Map<String, Object?> get _payload {
    final name = client.nameFor(client.callNumber);
    final badge = client.simBadge(client.callSubId);
    return {
      'name': name == client.callNumber ? '' : name,
      'number': client.callNumber,
      'sim': badge.isEmpty ? '' : 'الخط $badge',
      'status': client.call == CallState.ringing
          ? 'بيرن...'
          : client.connecting
          ? 'جاري الاتصال…'
          : 'بيتصل...',
      'started': client.callStarted?.millisecondsSinceEpoch ?? 0,
      'controls': client.controlsAvailable,
      'muted': client.muted,
      'held': client.held,
      'canHold': client.canHold,
      'recording': client.recorder.recording,
      'canRecord': client.canRecordCall || client.recorder.recording,
    };
  }

  void _sync() {
    // Ringing is shown by CallKit; the in-call screen is for the call itself.
    final show = client.call == CallState.active;
    if (show) {
      _channel.invokeMethod(_shown ? 'update' : 'show', _payload);
      _shown = true;
    } else if (_shown) {
      _shown = false;
      _channel.invokeMethod('hide');
    }
  }

  void dispose() => client.removeListener(_sync);
}
