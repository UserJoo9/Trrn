import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Call audio on the phone the user carries: plays the other person's voice
/// and captures this phone's microphone (16 kHz mono PCM16, 20 ms frames).
///
/// iOS: VoiceEngine in ios/Runner/AppDelegate.swift (AVAudioEngine in the
/// CallKit audio session). Android: VoiceEngine.kt.
class Voice {
  Voice({required this.onMic}) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'mic' && call.arguments is Uint8List) {
        onMic(call.arguments as Uint8List);
      }
    });
  }

  static const _channel = MethodChannel('trrn/voice');

  /// A 20 ms frame from this phone's microphone.
  final void Function(Uint8List frame) onMic;

  bool _running = false;
  bool get running => _running;

  /// Starts playback, and the microphone when [mic] (only when the SIM
  /// phone can put it into the call).
  bool _mic = false;

  Future<void> start({bool mic = false}) async {
    // The microphone became needed (or not): restart with the new setting.
    if (_running && _mic != mic) await stop();
    if (_running) return;
    _mic = mic;
    debugPrint('[TrrnVoice] Dart start');
    _running = true;
    try {
      await _channel.invokeMethod('start', {'mic': mic});
    } on PlatformException {
      _running = false;
    }
  }

  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    try {
      await _channel.invokeMethod('stop');
    } on PlatformException {
      // Already stopped.
    }
  }

  void play(Uint8List frame) {
    if (_running) _channel.invokeMethod('play', frame);
  }

  Future<void> setSpeaker(bool on) async {
    try {
      await _channel.invokeMethod('setSpeaker', {'on': on});
    } on MissingPluginException {
      // Handled natively on iOS via CallKit audio route.
    } on PlatformException {
      // Device has no speaker communication route.
    }
  }

  Future<void> setMuted(bool on) async {
    try {
      await _channel.invokeMethod('setMuted', {'on': on});
    } on MissingPluginException {
      // Handled natively on iOS via CallKit mute.
    } on PlatformException {
      // Ignore if not supported.
    }
  }
}
