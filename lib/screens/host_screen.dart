import 'package:material_ui/material_ui.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../host_service.dart';
import '../sims.dart';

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
              _SimsCard(host: _host),
              const SizedBox(height: 8),
              const Text(
                'صوت المكالمة لسه على التليفون ده (السماعة أو السبيكر أو سماعة بلوتوث) '
                'لحد ما قطعة الـESP32 توصل.',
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

/// Per-SIM settings: relay calls / SMS, and which SIM new calls and messages use.
class _SimsCard extends StatelessWidget {
  const _SimsCard({required this.host});
  final HostService host;

  @override
  Widget build(BuildContext context) {
    final settings = host.simSettings;
    final sims = host.sims;
    void save(void Function(SimSettings s) change) {
      final next = SimSettings.fromJson(settings.toJson());
      change(next);
      host.updateSimSettings(next);
    }

    final choices = [
      const DropdownMenuItem(value: SimChoice.system, child: Text('الافتراضي')),
      if (sims.length > 1)
        const DropdownMenuItem(
          value: SimChoice.ask,
          child: Text('اسأل كل مرة'),
        ),
      for (final sim in sims)
        DropdownMenuItem(value: sim.subId, child: Text(sim.label)),
    ];
    int valid(int v) => choices.any((c) => c.value == v) ? v : SimChoice.system;

    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              title: Text(
                'الخطوط',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              subtitle: sims.isEmpty
                  ? const Text('مفيش شريحة شغالة، أو صلاحية التليفون ناقصة')
                  : null,
            ),
            for (final sim in sims) ...[
              ListTile(
                leading: CircleAvatar(child: Text(sim.badge)),
                title: Text(sim.label),
                subtitle: sim.number.isEmpty
                    ? null
                    : Text(sim.number, textDirection: TextDirection.ltr),
              ),
              SwitchListTile(
                title: const Text('ابعت المكالمات'),
                value: settings.callsOn(sim.subId),
                onChanged: (v) => save((s) => s.relayCalls[sim.subId] = v),
              ),
              SwitchListTile(
                title: const Text('ابعت الرسايل'),
                value: settings.smsOn(sim.subId),
                onChanged: (v) => save((s) => s.relaySms[sim.subId] = v),
              ),
            ],
            if (sims.isNotEmpty) ...[
              ListTile(
                title: const Text('المكالمات الجديدة من'),
                subtitle: DropdownButton<int>(
                  isExpanded: true,
                  value: valid(settings.callSim),
                  items: choices,
                  onChanged: (v) => save((s) => s.callSim = v ?? 0),
                ),
              ),
              ListTile(
                title: const Text('الرسايل الجديدة من'),
                subtitle: DropdownButton<int>(
                  isExpanded: true,
                  value: valid(settings.smsSim),
                  items: choices,
                  onChanged: (v) => save((s) => s.smsSim = v ?? 0),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
