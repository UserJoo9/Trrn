import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../board_link.dart';
import '../board_updater.dart';
import '../host_service.dart';

/// "إعداد البوردة": finds the ESP32 board, sets its Wi-Fi, restarts it and
/// guides pairing it with this phone over Bluetooth.
///
/// Commands go through [HostService.board] (UDP). A USB serial transport can
/// implement the same BoardTransport later for setup over a cable.
class BoardSetupScreen extends StatefulWidget {
  const BoardSetupScreen({super.key, required this.host});
  final HostService host;

  @override
  State<BoardSetupScreen> createState() => _BoardSetupScreenState();
}

class _BoardSetupScreenState extends State<BoardSetupScreen> {
  static const _methods = MethodChannel('trrn/telephony');
  final _ssid = TextEditingController();
  final _password = TextEditingController();
  bool _hidePassword = true;
  String? _result;

  HostService get host => widget.host;

  @override
  void initState() {
    super.initState();
    _methods.invokeMethod<String>('wifiName').then((name) {
      if (mounted && (name ?? '').isNotEmpty && _ssid.text.isEmpty) {
        setState(() => _ssid.text = name!);
      }
    });
    host.board.refreshBluetooth().then((_) => host.board.command('STATUS'));
    BoardUpdater.instance.loadVersion();
  }

  @override
  void dispose() {
    _ssid.dispose();
    _password.dispose();
    super.dispose();
  }

  void _sendWifi() {
    final ssid = _ssid.text.trim();
    if (ssid.isEmpty) return;
    host.board.lastReply = '';
    host.board.command('WIFI:$ssid\t${_password.text}');
    setState(() => _result = 'wifi');
    // The board restarts and tries the network: ask how it went.
    for (final s in const [15, 30, 50, 80]) {
      Future<void>.delayed(Duration(seconds: s), () {
        if (mounted) host.board.command('STATUS');
      });
    }
  }

  void _reboot() {
    host.board.lastReply = '';
    host.board.command('REBOOT');
    setState(() => _result = 'reboot');
  }

  /// Where the board's Wi-Fi stands, from its status.
  static String _wifiState(BoardLink board) {
    if (board.firmware.isEmpty) return '';
    if (board.ip.isNotEmpty) {
      return 'البوردة داخلة على «${board.wifi}» وعنوانها ${board.ip}';
    }
    final err = board.wifiErr;
    final why = switch (err) {
      0 => 'لسه بتحاول',
      15 || 202 || 204 || 2 => 'الباسورد غلط',
      201 => 'مش لاقية الشبكة دي (لازم تكون 2.4 جيجا وقريبة)',
      _ => 'ما قدرتش تدخل (كود $err)',
    };
    return 'البوردة بتحاول تدخل على «${board.wifi}»: $why';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([host.board, BoardUpdater.instance]),
      builder: (context, _) {
        final board = host.board;
        final theme = Theme.of(context);
        final scheme = theme.colorScheme;
        return Scaffold(
          appBar: AppBar(title: const Text('إعداد البوردة')),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              Card.filled(
                color: board.found
                    ? scheme.primaryContainer
                    : scheme.surfaceContainerHighest,
                child: ListTile(
                  leading: Icon(
                    board.found ? Icons.memory : Icons.search,
                    color: board.found ? scheme.onPrimaryContainer : null,
                  ),
                  title: Text(
                    board.cableUp
                        ? 'البوردة متوصلة بالكابل'
                        : board.found
                        ? 'لقيت البوردة على الواي فاي'
                        : board.btPaired
                        ? 'بكلّم البوردة بالبلوتوث'
                        : 'بدوّر على البوردة...',
                  ),
                  subtitle: Text(
                    board.found
                        ? [
                            if (board.wifi.isNotEmpty) 'واي فاي: ${board.wifi}',
                            if (board.ip.isNotEmpty) board.ip,
                            if (board.firmware.isNotEmpty)
                              'نسخة ${board.firmware}',
                          ].join(' · ')
                        : board.btPaired
                        ? 'البوردة مش على شبكة التليفون ده دلوقتي، فبكلّمها بالبلوتوث: '
                              'تقدر تختار لها شبكة من تحت.'
                              '${board.firmware.isEmpty ? '' : ' · نسخة ${board.firmware}'}'
                        : 'اربط البوردة بالبلوتوث الأول (خطوة ١)، أو شغّل الـhotspot على '
                              'التليفون ده باسم Trrn وباسورد trrn12345.',
                  ),
                ),
              ),
              const SizedBox(height: 24),
              _Header('١. البلوتوث'),
              Card.outlined(
                child: Column(
                  children: [
                    ListTile(
                      leading: Icon(
                        board.bluetooth == 'connected' || board.btPaired
                            ? Icons.bluetooth_connected
                            : Icons.bluetooth,
                        color: board.bluetooth == 'connected'
                            ? scheme.primary
                            : null,
                      ),
                      title: Text(switch (board.bluetooth) {
                        'connected' => 'مربوطة بالتليفون ده',
                        'known' => 'متسجلة بس مش متوصلة دلوقتي',
                        _ => 'لسه مش مربوطة',
                      }),
                      subtitle: const Text(
                        'من إعدادات البلوتوث اختار "Trrn Bridge" واعمل ربط، ولو سأل عن '
                        'المكالمات أو جهات الاتصال وافق.',
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: FilledButton.tonalIcon(
                          onPressed: () =>
                              _methods.invokeMethod('openBluetoothSettings'),
                          icon: const Icon(Icons.settings_bluetooth),
                          label: const Text('افتح إعدادات البلوتوث'),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              _Header('٢. الواي فاي بتاع البوردة'),
              Card.outlined(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        'الشبكة اللي البوردة تدخل عليها (واي فاي البيت مثلًا). '
                        'لو ما قدرتش تدخل عليها خلال 30 ثانية بترجع لـ Trrn.',
                        style: theme.textTheme.bodyMedium,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'الأحسن تكون شبكة البيت نفسها اللي التليفونين عليها، مش الـhotspot. '
                        'البوردة بتشوف شبكات 2.4 جيجا بس.',
                        style: theme.textTheme.bodySmall,
                      ),
                      const SizedBox(height: 8),
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: TextButton.icon(
                          onPressed: board.reachable && !board.scanning
                              ? board.scan
                              : null,
                          icon: board.scanning
                              ? const SizedBox.square(
                                  dimension: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.wifi_find),
                          label: const Text('الشبكات اللي البوردة شايفاها'),
                        ),
                      ),
                      for (final n in board.networks)
                        ListTile(
                          dense: true,
                          leading: Icon(
                            n.rssi > -60
                                ? Icons.network_wifi
                                : n.rssi > -75
                                ? Icons.network_wifi_2_bar
                                : Icons.network_wifi_1_bar,
                          ),
                          title: Text(n.ssid),
                          subtitle: Text('قناة ${n.channel} · ${n.rssi} dBm'),
                          onTap: () => setState(() => _ssid.text = n.ssid),
                        ),
                      const SizedBox(height: 16),
                      TextField(
                        controller: _ssid,
                        decoration: const InputDecoration(
                          labelText: 'اسم الشبكة',
                          prefixIcon: Icon(Icons.wifi),
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _password,
                        obscureText: _hidePassword,
                        decoration: InputDecoration(
                          labelText: 'الباسورد',
                          prefixIcon: const Icon(Icons.lock_outline),
                          border: const OutlineInputBorder(),
                          suffixIcon: IconButton(
                            icon: Icon(
                              _hidePassword
                                  ? Icons.visibility
                                  : Icons.visibility_off,
                            ),
                            onPressed: () =>
                                setState(() => _hidePassword = !_hidePassword),
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        _wifiState(board),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: board.ip.isNotEmpty
                              ? scheme.primary
                              : board.wifiErr != 0
                              ? scheme.error
                              : null,
                        ),
                      ),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: board.reachable ? _sendWifi : null,
                        icon: const Icon(Icons.send),
                        label: const Text('ابعتها للبوردة'),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 24),
              _Header('٣. توفير الطاقة'),
              Card.outlined(
                child: SwitchListTile(
                  secondary: const Icon(Icons.bolt_outlined),
                  title: const Text('وضع توفير الطاقة (Eco)'),
                  subtitle: const Text(
                    'يقلّل استهلاك البوردة في وضع الانتظار ويرجع لأعلى أداء قبل المكالمة تلقائياً بدون أي تأثير على الصوت',
                  ),
                  value: board.eco,
                  onChanged: board.reachable ? board.setEco : null,
                ),
              ),
              const SizedBox(height: 24),
              _Header('٤. إعادة تشغيل'),
              Card.outlined(
                child: ListTile(
                  leading: const Icon(Icons.restart_alt),
                  title: const Text('إعادة تشغيل البوردة'),
                  trailing: OutlinedButton(
                    onPressed: board.reachable ? _reboot : null,
                    child: const Text('ريستارت'),
                  ),
                ),
              ),
              const SizedBox(height: 24),
              _Header('٥. تحديث البوردة'),
              _UpdateCard(host: host),
              if (_result != null) ...[
                const SizedBox(height: 16),
                _ResultCard(kind: _result!, reply: board.lastReply),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _UpdateCard extends StatelessWidget {
  const _UpdateCard({required this.host});
  final HostService host;

  @override
  Widget build(BuildContext context) {
    final board = host.board;
    final up = BoardUpdater.instance;
    final scheme = Theme.of(context).colorScheme;
    final current = board.firmware;
    final latest = up.bundledVersion;
    final upToDate = current.isNotEmpty && current == latest;
    final inCall = board.audioRate != 0;
    return Card.outlined(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.system_update_alt),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'على البوردة: ${current.isEmpty ? '—' : current}'
                    '   ·   مع التطبيق: ${latest.isEmpty ? '—' : latest}',
                  ),
                ),
              ],
            ),
            if (up.state == 'sending' || up.state == 'restarting') ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(
                value: up.state == 'sending' ? up.progress : null,
              ),
              const SizedBox(height: 8),
              Text(
                up.state == 'sending'
                    ? '${up.message} ${(up.progress * 100).round()}٪'
                    : up.message,
              ),
            ] else if (up.state == 'done' || up.state == 'failed') ...[
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    up.state == 'done'
                        ? Icons.check_circle
                        : Icons.error_outline,
                    color: up.state == 'done' ? scheme.primary : scheme.error,
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: Text(up.message)),
                ],
              ),
            ] else if (inCall) ...[
              const SizedBox(height: 8),
              const Text('فيه مكالمة شغالة على البوردة، التحديث بعد ما تخلص.'),
            ],
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed:
                  board.found &&
                      !upToDate &&
                      !up.busy &&
                      !inCall &&
                      latest.isNotEmpty
                  ? () => up.update(board)
                  : null,
              icon: const Icon(Icons.download),
              label: Text(upToDate ? 'البوردة على آخر نسخة' : 'حدّث البوردة'),
            ),
          ],
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(4, 0, 4, 8),
      child: Text(
        text,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

class _ResultCard extends StatelessWidget {
  const _ResultCard({required this.kind, required this.reply});
  final String kind;
  final String reply;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final waiting = reply.isEmpty;
    final ok = reply == 'OK';
    final text = waiting
        ? 'بعتّ للبوردة، مستني ردها...'
        : ok
        ? (kind == 'wifi'
              ? 'البوردة حفظت الشبكة وهتعمل ريستارت وتدخل عليها. لو الشبكة دي مش هي '
                    'اللي التليفون ده عليها، البوردة هتختفي من هنا لحد ما يبقوا على نفس الشبكة.'
              : 'البوردة بتعمل ريستارت، هترجع تظهر خلال ثواني.')
        : 'البوردة رفضت: $reply';
    return Card.filled(
      color: waiting
          ? scheme.surfaceContainerHighest
          : ok
          ? scheme.primaryContainer
          : scheme.errorContainer,
      child: ListTile(
        leading: Icon(
          waiting
              ? Icons.hourglass_top
              : ok
              ? Icons.check_circle
              : Icons.error_outline,
        ),
        title: Text(text),
      ),
    );
  }
}
