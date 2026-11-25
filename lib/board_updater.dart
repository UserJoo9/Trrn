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
    if (address == null || !board.found) {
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

    Socket? socket;
    try {
      socket = await Socket.connect(
        address,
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
      socket.write('TRRN-OTA ${image.length} $hash\n');
      final ready = await next(const Duration(seconds: 10));
      if (ready != 'READY') {
        _set('failed', _why(ready));
        return;
      }
      // Send while reading the board's progress lines.
      final sending = () async {
        const chunk = 16384;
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
        final line = await next(const Duration(seconds: 30));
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
        _set('failed', _why(last));
        return;
      }
    } finally {
      await sub.cancel();
      socket.destroy();
    }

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
