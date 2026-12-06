import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Metadata for one recorded call saved on this phone as a 16 kHz mono WAV.
class CallRecording {
  const CallRecording({
    required this.id,
    required this.path,
    required this.number,
    required this.name,
    required this.started,
    required this.durationMs,
    required this.outgoing,
    required this.sim,
    required this.sizeBytes,
  });

  /// [dir] is where recordings live now: iOS moves the app's folder on
  /// updates, so a saved absolute path is re-pointed at the same file name in
  /// [dir].
  factory CallRecording.fromJson(Object? raw, {String? dir}) {
    final m = raw is Map ? raw : const {};
    final saved = '${m['path'] ?? ''}';
    final file = saved.split('/').last;
    return CallRecording(
      id: '${m['id'] ?? ''}',
      path: dir != null && file.isNotEmpty ? '$dir/$file' : saved,
      number: '${m['number'] ?? ''}',
      name: '${m['name'] ?? ''}',
      started: DateTime.fromMillisecondsSinceEpoch(
        (m['startedMs'] as num?)?.toInt() ?? 0,
      ),
      durationMs: (m['durationMs'] as num?)?.toInt() ?? 0,
      outgoing: m['outgoing'] == true,
      sim: '${m['sim'] ?? ''}',
      sizeBytes: (m['sizeBytes'] as num?)?.toInt() ?? 0,
    );
  }

  final String id;
  final String path;
  final String number;
  final String name;
  final DateTime started;
  final int durationMs;
  final bool outgoing;
  final String sim;
  final int sizeBytes;

  Map<String, Object?> toJson() => {
    'id': id,
    'path': path,
    'number': number,
    'name': name,
    'startedMs': started.millisecondsSinceEpoch,
    'durationMs': durationMs,
    'outgoing': outgoing,
    'sim': sim,
    'sizeBytes': sizeBytes,
  };
}

/// Records calls on the carried phone (Android and iOS) by mixing the two
/// 16 kHz mono PCM16 streams (remote caller downlink + local mic uplink) into
/// a standard WAV file, and handles playback, sharing, and deletion.
class CallRecorder extends ChangeNotifier {
  CallRecorder() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'playbackEnded') {
        _onPlaybackEnded();
      }
    });
  }

  static const int sampleRate = 16000;
  static const int _maxQueueSamples = 3200; // 200 ms cap per stream
  static const String _autoKey = 'client_auto_record';
  static const _channel = MethodChannel('trrn/recordings');

  List<CallRecording> items = [];
  bool autoRecord = false;
  bool recording = false;
  DateTime? startedAt;

  String? playingId;
  bool playing = false;
  int positionMs = 0;
  int durationMs = 0;

  String? _dir;
  RandomAccessFile? _file;
  Stopwatch? _clock;
  Timer? _flushTimer;
  Timer? _playTimer;
  int _writtenSamples = 0;
  final ListQueue<int> _down = ListQueue<int>();
  final ListQueue<int> _up = ListQueue<int>();
  String _activeId = '';
  String _activePath = '';
  String _activeNumber = '';
  String _activeName = '';
  bool _activeOutgoing = false;
  String _activeSim = '';
  bool _stopping = false;

  Duration get elapsed {
    if (!recording) return Duration.zero;
    return Duration(milliseconds: (_writtenSamples * 1000) ~/ sampleRate);
  }

  Future<void> load({String? overrideDir}) async {
    final prefs = await SharedPreferences.getInstance();
    autoRecord = prefs.getBool(_autoKey) ?? false;
    _dir = overrideDir ?? await _resolveDir();
    if (_dir == null) return;
    final indexFile = File('$_dir/recordings.json');
    if (await indexFile.exists()) {
      try {
        final raw = jsonDecode(await indexFile.readAsString());
        if (raw is List) {
          final loaded = <CallRecording>[];
          for (final entry in raw) {
            final rec = CallRecording.fromJson(entry, dir: _dir);
            if (rec.id.isNotEmpty && await File(rec.path).exists()) {
              loaded.add(rec);
            }
          }
          items = loaded;
        }
      } on FormatException {
        items = [];
      }
    }
    notifyListeners();
  }

  Future<void> setAutoRecord(bool on) async {
    if (autoRecord == on) return;
    autoRecord = on;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoKey, on);
    notifyListeners();
  }

  Future<bool> start({
    required String number,
    required String name,
    required bool outgoing,
    required String sim,
    String? overrideDir,
  }) async {
    if (recording || _stopping) return false;
    _dir = overrideDir ?? _dir ?? await _resolveDir();
    if (_dir == null) return false;

    final dir = Directory(_dir!);
    if (!await dir.exists()) await dir.create(recursive: true);

    final now = DateTime.now();
    final id = '${now.millisecondsSinceEpoch}';
    final safe = number.replaceAll(RegExp(r'[^0-9+]'), '');
    final suffix = safe.isEmpty ? 'unknown' : safe;
    final path = '${dir.path}/call_${id}_$suffix.wav';

    final raf = await File(path).open(mode: FileMode.writeOnly);
    await raf.writeFrom(buildWavHeader(0));

    _down.clear();
    _up.clear();
    _writtenSamples = 0;
    _activeId = id;
    _activePath = path;
    _activeNumber = number;
    _activeName = name;
    _activeOutgoing = outgoing;
    _activeSim = sim;
    startedAt = now;
    _file = raf;
    recording = true;
    _clock = Stopwatch()..start();
    _flushTimer = Timer.periodic(
      const Duration(milliseconds: 20),
      (_) => _flush(),
    );
    notifyListeners();
    return true;
  }

  void feedDownlink(Uint8List pcm) {
    if (!recording) return;
    _pushSamples(_down, pcm);
  }

  void feedUplink(Uint8List pcm) {
    if (!recording) return;
    _pushSamples(_up, pcm);
  }

  void _pushSamples(ListQueue<int> queue, Uint8List pcm) {
    final len = pcm.length & ~1;
    if (len <= 0) return;
    final bd = ByteData.sublistView(pcm, 0, len);
    for (var i = 0; i < len; i += 2) {
      queue.addLast(bd.getInt16(i, Endian.little));
    }
    while (queue.length > _maxQueueSamples) {
      queue.removeFirst();
    }
  }

  void _flush() {
    if (!recording || _file == null || _clock == null) return;
    final target = (_clock!.elapsedMicroseconds * sampleRate) ~/ 1000000;
    final need = (target - _writtenSamples).clamp(0, sampleRate);
    if (need <= 0) return;
    _writeMixedSamples(need);
  }

  void _writeMixedSamples(int count) {
    final raf = _file;
    if (raf == null || count <= 0) return;
    final out = Uint8List(count * 2);
    final bd = ByteData.sublistView(out);
    for (var i = 0; i < count; i++) {
      final d = _down.isNotEmpty ? _down.removeFirst() : 0;
      final u = _up.isNotEmpty ? _up.removeFirst() : 0;
      bd.setInt16(i * 2, clampSample(d + u), Endian.little);
    }
    raf.writeFromSync(out);
    _writtenSamples += count;
  }

  Future<CallRecording?> stop() async {
    if (!recording || _stopping) return null;
    _stopping = true;
    recording = false;
    _flushTimer?.cancel();
    _flushTimer = null;
    _clock?.stop();
    _clock = null;

    final tail = (_down.length > _up.length ? _down.length : _up.length)
        .clamp(0, 1600);
    if (tail > 0) _writeMixedSamples(tail);

    final raf = _file;
    _file = null;
    _down.clear();
    _up.clear();

    CallRecording? saved;
    try {
      saved = await _finish(raf);
    } finally {
      startedAt = null;
      _stopping = false;
      notifyListeners();
    }
    return saved;
  }

  /// Writes the WAV header and adds the recording to the list.
  Future<CallRecording?> _finish(RandomAccessFile? raf) async {
    CallRecording? saved;
    if (raf != null) {
      final dataBytes = _writtenSamples * 2;
      await raf.setPosition(0);
      await raf.writeFrom(buildWavHeader(dataBytes));
      await raf.flush();
      await raf.close();

      final file = File(_activePath);
      final size = await file.exists() ? await file.length() : 0;
      final durMs = (_writtenSamples * 1000) ~/ sampleRate;
      if (dataBytes > 0) {
        saved = CallRecording(
          id: _activeId,
          path: _activePath,
          number: _activeNumber,
          name: _activeName,
          started: startedAt ?? DateTime.now(),
          durationMs: durMs,
          outgoing: _activeOutgoing,
          sim: _activeSim,
          sizeBytes: size,
        );
        items = [saved, ...items];
        await _saveIndex();
      } else if (await file.exists()) {
        await file.delete();
      }
    }

    return saved;
  }

  Future<void> deleteRecording(String id) async {
    if (playingId == id) await stopPlayback();
    final idx = items.indexWhere((r) => r.id == id);
    if (idx < 0) return;
    final target = items[idx];
    items = [...items]..removeAt(idx);
    final f = File(target.path);
    if (await f.exists()) await f.delete();
    await _saveIndex();
    notifyListeners();
  }

  Future<void> play(CallRecording rec) async {
    if (playingId == rec.id && !playing) {
      await _channel.invokeMethod('resume');
      playing = true;
      _startPlayPoll();
      notifyListeners();
      return;
    }
    await stopPlayback();
    playingId = rec.id;
    durationMs = rec.durationMs;
    positionMs = 0;
    try {
      final nativeDur = await _channel.invokeMethod<int>('play', {
        'path': rec.path,
      });
      if (nativeDur != null && nativeDur > 0) durationMs = nativeDur;
      playing = true;
      _startPlayPoll();
    } on PlatformException {
      playingId = null;
      playing = false;
    }
    notifyListeners();
  }

  Future<void> pause() async {
    if (!playing) return;
    await _channel.invokeMethod('pause').catchError((_) {});
    playing = false;
    _playTimer?.cancel();
    _playTimer = null;
    notifyListeners();
  }

  Future<void> seek(int ms) async {
    if (playingId == null) return;
    positionMs = ms.clamp(0, durationMs);
    await _channel.invokeMethod('seek', {'ms': positionMs}).catchError((_) {});
    notifyListeners();
  }

  Future<void> stopPlayback() async {
    _playTimer?.cancel();
    _playTimer = null;
    if (playingId != null) {
      await _channel.invokeMethod('stopPlay').catchError((_) {});
    }
    playingId = null;
    playing = false;
    positionMs = 0;
    durationMs = 0;
    notifyListeners();
  }

  Future<void> share(CallRecording rec) async {
    await _channel.invokeMethod('share', {
      'path': rec.path,
      'title': rec.name.isNotEmpty ? rec.name : rec.number,
    });
  }

  void _startPlayPoll() {
    _playTimer?.cancel();
    _playTimer = Timer.periodic(const Duration(milliseconds: 250), (_) async {
      if (!playing) return;
      try {
        final pos = await _channel.invokeMethod<int>('position');
        if (pos != null) {
          positionMs = pos;
          notifyListeners();
        }
      } on PlatformException {
        // Ignore poll error during teardown.
      }
    });
  }

  void _onPlaybackEnded() {
    _playTimer?.cancel();
    _playTimer = null;
    playing = false;
    playingId = null;
    positionMs = 0;
    notifyListeners();
  }

  Future<void> _saveIndex() async {
    if (_dir == null) return;
    final file = File('$_dir/recordings.json');
    await file.writeAsString(
      jsonEncode([for (final r in items) r.toJson()]),
    );
  }

  Future<String?> _resolveDir() async {
    try {
      return await _channel.invokeMethod<String>('dir');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Clamps a summed PCM16 sample into signed 16-bit range without wraparound.
  @visibleForTesting
  static int clampSample(int value) => value.clamp(-32768, 32767);

  /// Builds a standard 44-byte RIFF/WAVE PCM header (16 kHz, mono, 16-bit).
  @visibleForTesting
  static Uint8List buildWavHeader(int dataBytes) {
    final header = Uint8List(44);
    final bd = ByteData.sublistView(header);
    // RIFF chunk
    header.setRange(0, 4, 'RIFF'.codeUnits);
    bd.setUint32(4, 36 + dataBytes, Endian.little);
    header.setRange(8, 12, 'WAVE'.codeUnits);
    // fmt subchunk
    header.setRange(12, 16, 'fmt '.codeUnits);
    bd.setUint32(16, 16, Endian.little); // Subchunk1Size (PCM)
    bd.setUint16(20, 1, Endian.little); // AudioFormat = 1 (PCM)
    bd.setUint16(22, 1, Endian.little); // NumChannels = 1
    bd.setUint32(24, sampleRate, Endian.little); // SampleRate = 16000
    bd.setUint32(28, sampleRate * 2, Endian.little); // ByteRate
    bd.setUint16(32, 2, Endian.little); // BlockAlign
    bd.setUint16(34, 16, Endian.little); // BitsPerSample
    // data subchunk
    header.setRange(36, 40, 'data'.codeUnits);
    bd.setUint32(40, dataBytes, Endian.little);
    return header;
  }

  @override
  void dispose() {
    _flushTimer?.cancel();
    _playTimer?.cancel();
    super.dispose();
  }
}
