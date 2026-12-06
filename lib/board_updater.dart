import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'board_link.dart';

/// Updates the board's firmware from this phone over Wi-Fi.
///
/// The firmware ships with the app (assets/firmware/trrn-bridge.bin and
/// version.txt). The board (1.3.0 and later) listens on TCP 47803:
///   app -> `TRRN-OTA <size> <sha256>\n`, board -> `READY`;
///   app -> the image, board -> `PROGRESS <bytes>` ... `OK` or `ERR <why>`.
/// The board checks the hash, switches to the new version and restarts; if
/// that version does not start properly it goes back to the old one.
class BoardUpdater extends ChangeNotifier {
  BoardUpdater._();
  static final instance = BoardUpdater._();

  static const port = 47803;

  /// idle, sending, restarting, done, failed.
  String state = 'idle';

  /// 0..1 while sending.
  double progress = 0;

  /// What happened, for the screen (Egyptian Arabic).
  String message = '';

  String bundledVersion = '';

  bool get busy => state == 'sending' || state == 'restarting';

  Future<void> loadVersion() async {
    if (bundledVersion.isNotEmpty) return;
    try {
      bundledVersion = (await rootBundle.loadString(
        'assets/firmware/version.txt',
      )).trim();
      notifyListeners();
    } on FlutterError {
      bundledVersion = '';
    }
  }

  void _set(String s, String m, [double? p]) {
    state = s;
    message = m;
    if (p != null) progress = p;
    notifyListeners();
  }

  Future<void> update(BoardLink board) async {
    if (busy) return;
    final address = board.address;
    if (!board.cableUp && (address == null || !board.found)) {
      _set('failed', 'مش لاقي البوردة على الشبكة.');
      return;
    }
    if (board.audioRate != 0) {
      _set('failed', 'فيه مكالمة شغالة على البوردة، حدّثها بعد ما تخلص.');
      return;
    }
    await loadVersion();
    final image = (await rootBundle.load('assets/firmware/trrn-bridge.bin'))
        .buffer
        .asUint8List();
    final hash = sha256.convert(image).toString();
    _set('sending', 'ببعت النسخة $bundledVersion للبوردة...', 0);
    if (board.cableUp) {
      final ok = await _overCable(board, image, sha256.convert(image).bytes);
      if (ok) {
        await _waitForVersion(board);
        return;
      }
      // If the board is also reachable on Wi-Fi (e.g. 1.9.3 USB task panic),
      // wait briefly for it to come back and fall back to Wi-Fi TCP OTA.
      if (address == null) return;
      _set('sending', 'تحديث الكابل فشل، بحاول بالواي فاي...', 0);
      await Future<void>.delayed(const Duration(seconds: 4));
    }

    Socket? socket;
    try {
      socket = await Socket.connect(
        address!,
        port,
        timeout: const Duration(seconds: 5),
      );
    } on SocketException {
      _set(
        'failed',
        'النسخة اللي على البوردة دلوقتي (${board.firmware.isEmpty ? 'قديمة' : board.firmware}) '
            'لسه ما بتعرفش تتحدث من التليفون. محتاجة تتحدث مرة واحدة بالكابل من الكمبيوتر، '
            'وبعدها كل التحديثات من هنا.',
      );
      return;
    }

    final lines = StreamController<String>();
    final sub = socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(lines.add, onDone: lines.close, onError: (_) => lines.close());
    final queue = StreamIterator(lines.stream);

    Future<String?> next(Duration timeout) async {
      try {
        return await queue.moveNext().timeout(timeout) ? queue.current : null;
      } on TimeoutException {
        return null;
      }
    }

    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
      board.command('COEX:WIFI');
      _set('sending', 'البوردة بتجهّز مساحة التحديث (ثواني)...', 0);
      socket.write('TRRN-OTA ${image.length} $hash\n');
      // Firmware <= 1.9.3 erases the full OTA slot synchronously before
      // sending READY, which can take 12-25s over Wi-Fi.
      final ready = await next(const Duration(seconds: 45));
      if (ready != 'READY') {
        _set(
          'failed',
          ready == null
              ? 'البوردة اتأخرت في تجهيز مساحة التحديث. جرّب تاني أو وصّلها بكابل OTG.'
              : _why(ready),
        );
        return;
      }
      _set('sending', 'ببعت النسخة $bundledVersion للبوردة...', 0);
      // Send in 4 KB chunks matching bridge_ota.c while reading progress lines.
      final sending = () async {
        const chunk = 4096;
        for (var i = 0; i < image.length; i += chunk) {
          socket!.add(
            Uint8List.sublistView(
              image,
              i,
              i + chunk > image.length ? image.length : i + chunk,
            ),
          );
          await socket.flush();
        }
      }();
      String? last;
      while (true) {
        final line = await next(const Duration(seconds: 45));
        if (line == null) break;
        if (line.startsWith('PROGRESS ')) {
          final done = int.tryParse(line.substring(9)) ?? 0;
          _set(
            'sending',
            'ببعت النسخة $bundledVersion للبوردة...',
            done / image.length,
          );
          continue;
        }
        last = line;
        break;
      }
      await sending.catchError((_) {});
      if (last != 'OK') {
        _set(
          'failed',
          last == null
              ? 'الاتصال بالبوردة اتقطع أثناء الإرسال (${(progress * 100).round()}٪). جرّب تاني.'
              : _why(last),
        );
        return;
      }
    } finally {
      board.command('COEX:BAL');
      await sub.cancel();
      socket.destroy();
    }

    await _waitForVersion(board);
  }

  /// Sends the image over the USB cable, one acknowledged chunk at a time.
  Future<bool> _overCable(
    BoardLink board,
    Uint8List image,
    List<int> digest,
  ) async {
    StreamController<Map<String, Object?>>? events =
        StreamController<Map<String, Object?>>();
    board.onOta = (e) => events?.add(e);
    final queue = StreamIterator(events.stream);
    // A wait that timed out leaves its moveNext pending: the next wait takes
    // it over (a second moveNext would throw "Already waiting for next").
    Future<bool>? pending;
    Future<Map<String, Object?>?> next([
      Duration wait = const Duration(seconds: 5),
    ]) async {
      final move = pending ??= queue.moveNext();
      try {
        final ok = await move.timeout(wait);
        pending = null;
        return ok ? queue.current : null;
      } on TimeoutException {
        return null;
      }
    }

    Uint8List u32(int v) =>
        Uint8List(4)..buffer.asByteData().setUint32(0, v, Endian.little);
    try {
      board.sendPacket(
        Uint8List.fromList([0x55, 0x42, ...u32(image.length), ...digest]),
      );
      // The board erases the whole update slot first (several seconds on
      // firmware 1.9.0), so wait long enough for "ready".
      var e = await next(const Duration(seconds: 40));
      debugPrint('[TrrnUpdate] cable: begin -> ${e?['state']} ${e?['detail'] ?? ''}');
      if (e?['state'] != 'ready') {
        _set('failed', _why(e == null ? null : 'ERR ${e['detail']}'));
        return false;
      }
      const chunk = 2048;
      var off = 0;
      var tries = 0;
      while (off < image.length) {
        final end = off + chunk > image.length ? image.length : off + chunk;
        board.sendPacket(
          Uint8List.fromList([
            0x55,
            0x44,
            ...u32(off),
            ...Uint8List.sublistView(image, off, end),
          ]),
        );
        e = await next();
        final at = (e?['at'] as num?)?.toInt();
        if (e?['state'] == 'err') {
          _set('failed', _why('ERR ${e?['detail']}'));
          return false;
        }
        if (at != null && at > off) {
          off = at;
          tries = 0;
          _set(
            'sending',
            'ببعت النسخة $bundledVersion للبوردة بالكابل...',
            off / image.length,
          );
        } else if (++tries > 8) {
          debugPrint('[TrrnUpdate] cable: no answer at $off');
          _set('failed', _why(null));
          return false;
        }
      }
      board.sendPacket(Uint8List.fromList([0x55, 0x46]));
      // The board checks the whole image before switching to it.
      e = await next(const Duration(seconds: 30));
      debugPrint('[TrrnUpdate] cable: finish -> ${e?['state']} ${e?['detail'] ?? ''}');
      if (e?['state'] != 'ok') {
        _set('failed', _why(e == null ? null : 'ERR ${e['detail']}'));
        return false;
      }
      return true;
    } finally {
      board.onOta = null;
      await events.close();
      events = null;
    }
  }

  Future<void> _waitForVersion(BoardLink board) async {
    // The board restarts into the new version; wait for its status.
    _set('restarting', 'البوردة بتعمل ريستارت على النسخة الجديدة...', 1);
    board.firmware = '';
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(seconds: 2));
      board.command('STATUS');
      if (board.firmware == bundledVersion) {
        _set('done', 'تمام، البوردة شغالة دلوقتي بنسخة $bundledVersion.');
        return;
      }
      if (board.firmware.isNotEmpty) {
        _set(
          'failed',
          'البوردة رجعت بنسخة ${board.firmware}: النسخة الجديدة ما اشتغلتش فرجعت للقديمة.',
        );
        return;
      }
    }
    _set(
      'failed',
      'البوردة ما رجعتش على الشبكة خلال دقيقة. استنى شوية أو اعملها ريستارت.',
    );
  }

  static String _why(String? reply) => switch (reply) {
    null => 'الاتصال بالبوردة اتقطع في النص. جرّب تاني.',
    final r when r.contains('busy') =>
      'فيه مكالمة شغالة على البوردة، حدّثها بعد ما تخلص.',
    final r when r.contains('checksum') =>
      'الملف وصل ناقص أو بايظ، والبوردة رفضته. جرّب تاني.',
    final r => 'البوردة رفضت التحديث: ${r.replaceFirst('ERR ', '')}',
  };
}
