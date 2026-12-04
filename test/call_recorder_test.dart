import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:trrn/call_recorder.dart';

Uint8List _pcmFrame(int sampleValue, int sampleCount) {
  final bytes = Uint8List(sampleCount * 2);
  final bd = ByteData.sublistView(bytes);
  for (var i = 0; i < sampleCount; i++) {
    bd.setInt16(i * 2, sampleValue, Endian.little);
  }
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('buildWavHeader writes valid 16 kHz mono PCM16 header', () {
    final header = CallRecorder.buildWavHeader(6400);
    expect(header.length, 44);
    expect(String.fromCharCodes(header.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(header.sublist(8, 12)), 'WAVE');
    expect(String.fromCharCodes(header.sublist(12, 16)), 'fmt ');
    expect(String.fromCharCodes(header.sublist(36, 40)), 'data');

    final bd = ByteData.sublistView(header);
    expect(bd.getUint32(4, Endian.little), 6436);
    expect(bd.getUint16(20, Endian.little), 1);
    expect(bd.getUint16(22, Endian.little), 1);
    expect(bd.getUint32(24, Endian.little), 16000);
    expect(bd.getUint16(34, Endian.little), 16);
    expect(bd.getUint32(40, Endian.little), 6400);
  });

  test('clampSample prevents int16 wraparound', () {
    expect(CallRecorder.clampSample(30000 + 30000), 32767);
    expect(CallRecorder.clampSample(-30000 - 30000), -32768);
    expect(CallRecorder.clampSample(1200 + 800), 2000);
  });

  test('records mixed downlink + uplink WAV and persists index', () async {
    SharedPreferences.setMockInitialValues({});
    final tmp = await Directory.systemTemp.createTemp('trrn_rec_test_');
    addTearDown(() => tmp.delete(recursive: true));

    final recorder = CallRecorder();
    await recorder.load(overrideDir: tmp.path);
    await recorder.setAutoRecord(true);
    expect(recorder.autoRecord, isTrue);

    final ok = await recorder.start(
      number: '+201001234567',
      name: 'Ahmed',
      outgoing: true,
      sim: '1',
      overrideDir: tmp.path,
    );
    expect(ok, isTrue);
    expect(recorder.recording, isTrue);

    recorder.feedDownlink(_pcmFrame(1000, 320));
    recorder.feedUplink(_pcmFrame(500, 320));
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final saved = await recorder.stop();
    expect(saved, isNotNull);
    expect(recorder.recording, isFalse);
    expect(recorder.items.length, 1);

    final wavFile = File(saved!.path);
    expect(await wavFile.exists(), isTrue);
    final bytes = await wavFile.readAsBytes();
    expect(bytes.length, greaterThan(44));
    expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF');
    final bd = ByteData.sublistView(bytes);
    expect(bd.getUint32(40, Endian.little), bytes.length - 44);
    expect(bd.getInt16(44, Endian.little), 1500);

    // Reload into a fresh instance to verify persistence.
    final reloaded = CallRecorder();
    await reloaded.load(overrideDir: tmp.path);
    expect(reloaded.autoRecord, isTrue);
    expect(reloaded.items.length, 1);
    expect(reloaded.items.first.name, 'Ahmed');

    await reloaded.deleteRecording(saved.id);
    expect(reloaded.items, isEmpty);
    expect(await wavFile.exists(), isFalse);
  });
}
