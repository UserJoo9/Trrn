import 'package:material_ui/material_ui.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../host_service.dart';

/// The SIM phone's screen: PIN, address, connected phones and a live log.
class HostScreen extends StatefulWidget {
  const HostScreen({super.key, required this.onChangeRole});

  final VoidCallback onChangeRole;

  @override
  State<HostScreen> createState() => _HostScreenState();
}

class _HostScreenState extends State<HostScreen> with WidgetsBindingObserver {
  final _host = HostService.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Keep the screen awake while the host screen is showing.
    WakelockPlus.enable();
    _host.start().then((_) => _host.requestPermissions());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _host.refreshPermissions();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    WakelockPlus.disable();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _host,
      builder: (context, _) {
        final text = Theme.of(context).textTheme;
        return Scaffold(
          appBar: AppBar(
            title: const Text('Trrn · تليفون الخط'),
            actions: [
              IconButton(
                tooltip: 'تغيير دور التليفون',
                icon: const Icon(Icons.swap_horiz),
                onPressed: () async {
                  await _host.stop();
                  widget.onChangeRole();
                },
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_host.error != null)
                Card(
                  color: Theme.of(context).colorScheme.errorContainer,
                  child: ListTile(
                    title: Text(_host.error!),
                    trailing: TextButton(
                      onPressed: _host.start,
                      child: const Text('حاول تاني'),
                    ),
                  ),
                ),
              if (_host.missingPermissions.isNotEmpty)
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.warning_amber),
                    title: const Text('في صلاحيات ناقصة'),
                    subtitle: Text(_host.missingPermissions.join('، ')),
                    trailing: TextButton(
                      onPressed: _host.requestPermissions,
                      child: const Text('اسمح'),
                    ),
                  ),
                ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    children: [
                      Text('كود الربط', style: text.titleMedium),
                      const SizedBox(height: 8),
                      SelectableText(
                        _host.pin,
                        style: text.displayMedium?.copyWith(letterSpacing: 8),
                        textDirection: TextDirection.ltr,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'العنوان: ${_host.addresses.isEmpty ? '...' : _host.addresses.join('  ·  ')}',
                        textDirection: TextDirection.ltr,
                      ),
                      TextButton(
                        onPressed: _host.resetPin,
                        child: const Text('كود جديد'),
                      ),
                    ],
                  ),
                ),
              ),
              Card(
                child: ListTile(
                  leading: Icon(
                    _host.clientCount > 0 ? Icons.link : Icons.link_off,
                  ),
                  title: Text(
                    _host.clientCount > 0
                        ? 'متوصل بـ ${_host.clientNames.join('، ')}'
                        : 'مفيش تليفون متوصل',
                  ),
                  subtitle: Text(_host.running ? 'شغال' : 'واقف'),
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'في الديمو ده: سيب التطبيق مفتوح والشاشة شغالة. صوت المكالمة لسه على التليفون ده '
                '(السماعة أو السبيكر أو سماعة بلوتوث) لحد ما قطعة الـESP32 توصل.',
              ),
              const SizedBox(height: 16),
              Text('السجل', style: text.titleMedium),
              for (final line in _host.log)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Text(line),
                ),
            ],
          ),
        );
      },
    );
  }
}
