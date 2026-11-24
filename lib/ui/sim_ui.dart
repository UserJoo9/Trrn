import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../client_service.dart';
import '../sims.dart';
import 'glass.dart';

/// Asks which SIM to use, like iOS asks on a dual-SIM iPhone. Returns the
/// subscription id, or null when cancelled.
Future<int?> pickSim(BuildContext context, List<Sim> sims, String title) {
  if (useNativeGlass) {
    return showCupertinoModalPopup<int>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: Text(title),
        actions: [
          for (final sim in sims)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context, sim.subId),
              child: Text(sim.label),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          isDefaultAction: true,
          onPressed: () => Navigator.pop(context),
          child: const Text('إلغاء'),
        ),
      ),
    );
  }
  return showModalBottomSheet<int>(
    context: context,
    builder: (context) => Directionality(
      textDirection: TextDirection.rtl,
      child: SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(title: Text(title)),
            for (final sim in sims)
              ListTile(
                leading: CircleAvatar(child: Text(sim.badge)),
                title: Text(sim.label),
                onTap: () => Navigator.pop(context, sim.subId),
              ),
          ],
        ),
      ),
    ),
  );
}

/// The SIM settings ("الخطوط"): a native SwiftUI sheet on the iPhone
/// (SimSettingsView in ios/Runner/AppDelegate.swift), a Material sheet on
/// Android.
Future<void> showSimSettings(BuildContext context, ClientService client) async {
  if (useNativeGlass) {
    const channel = MethodChannel('trrn/sims');
    channel.setMethodCallHandler((call) async {
      if (call.method == 'changed') {
        client.updateSimSettings(SimSettings.fromJson(call.arguments));
      }
    });
    await channel.invokeMethod('show', {
      'sims': [for (final s in client.sims) s.toJson()],
      'settings': client.simSettings.toJson(),
    });
    return;
  }
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (context) => Directionality(
      textDirection: TextDirection.rtl,
      child: ListenableBuilder(
        listenable: client,
        builder: (context, _) => _MaterialSimSettings(client: client),
      ),
    ),
  );
}

class _MaterialSimSettings extends StatelessWidget {
  const _MaterialSimSettings({required this.client});
  final ClientService client;

  @override
  Widget build(BuildContext context) {
    final settings = client.simSettings;
    final sims = client.sims;
    void save(void Function(SimSettings s) change) {
      final next = SimSettings.fromJson(settings.toJson());
      change(next);
      client.updateSimSettings(next);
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

    return SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            title: Text(
              'الخطوط',
              style: Theme.of(context).textTheme.titleLarge,
            ),
          ),
          if (sims.isEmpty)
            const ListTile(title: Text('تليفون الخط مبعتش خطوطه لسه')),
          for (final sim in sims) ...[
            ListTile(
              leading: CircleAvatar(child: Text(sim.badge)),
              title: Text(sim.label),
            ),
            SwitchListTile(
              title: const Text('المكالمات توصل هنا'),
              value: settings.callsOn(sim.subId),
              onChanged: (v) => save((s) => s.relayCalls[sim.subId] = v),
            ),
            SwitchListTile(
              title: const Text('الرسايل توصل هنا'),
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
    );
  }
}
