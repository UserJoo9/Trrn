import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../callkit.dart';
import '../client_service.dart';
import '../protocol.dart';
import '../ui/glass.dart';
import '../ui/phone_views.dart';
import '../ui/sim_ui.dart';

/// The screen on the phone the user carries.
class ClientScreen extends StatefulWidget {
  const ClientScreen({super.key, required this.onChangeRole});

  final VoidCallback onChangeRole;

  @override
  State<ClientScreen> createState() => _ClientScreenState();
}

class _ClientScreenState extends State<ClientScreen> {
  final _client = ClientService();
  // Tabs in the Phone app's order: recents, contacts, keypad, then messages.
  int _tab = 2;

  List<RecentRow> _recentRows = const [];
  Object? _rowsFrom;

  /// Recents rows, rebuilt only when the call log or the contacts change.
  List<RecentRow> get _rows {
    final groups = _client.recents.groups;
    final contacts = _client.contacts.merged();
    if (!identical(_rowsFrom, groups) ||
        !identical(_rowsContacts, contacts) ||
        !identical(_rowsSims, _client.sims)) {
      _rowsFrom = groups;
      _rowsContacts = contacts;
      _rowsSims = _client.sims;
      _recentRows = [
        for (final g in groups)
          RecentRow(
            group: g,
            name: _client.nameForCall(g.latest),
            sim: _client.simBadge(g.latest.subId),
            subtitle: switch (g.latest.type) {
              'outgoing' => 'مكالمة صادرة',
              'missed' => 'مكالمة فايتة',
              'rejected' => 'مكالمة مرفوضة',
              _ => 'مكالمة واردة',
            },
          ),
      ];
    }
    return _recentRows;
  }

  Object? _rowsContacts;
  Object? _rowsSims;

  /// Calls a number, asking which SIM first when the settings say so.
  Future<void> _dial(String number) async {
    int? subId;
    if (_client.askCallSim) {
      subId = await pickSim(context, _client.sims, 'تتصل من أنهي خط؟');
      if (subId == null) return;
    }
    _client.dial(number, subId: subId);
  }

  @override
  void initState() {
    super.initState();
    // Demo limitation: iOS suspends the app in the background, so keep it open.
    WakelockPlus.enable();
    _client.init();
  }

  @override
  void dispose() {
    WakelockPlus.disable();
    _client.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _client,
      builder: (context, _) {
        if (!_client.paired || _client.state == LinkState.wrongPin) {
          return _PairingView(
            client: _client,
            onChangeRole: widget.onChangeRole,
          );
        }
        // On the iPhone, CallKit rings for incoming calls. Once a call is
        // under way iOS only shows a green pill while the app is open (it
        // never shows its full screen for outgoing calls), so the app shows
        // its own call screen then.
        final showCall = CallKit.enabled
            ? _client.call == CallState.active
            : _client.call != CallState.idle;
        if (showCall) return _CallView(client: _client);
        // Calls missed while Recents is open count as seen.
        if (_tab == 0 && _client.recents.unseenMissed > 0) {
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _client.markMissedSeen(),
          );
        }
        return Scaffold(
          extendBody: useNativeGlass,
          appBar: AppBar(
            title: _StatusTitle(client: _client),
            actions: [
              PopupMenuButton<String>(
                onSelected: (v) {
                  if (v == 'sims') showSimSettings(context, _client);
                  if (v == 'forget') _client.forget();
                  if (v == 'role') widget.onChangeRole();
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'sims', child: Text('الخطوط')),
                  PopupMenuItem(value: 'forget', child: Text('فك الربط')),
                  PopupMenuItem(
                    value: 'role',
                    child: Text('تغيير دور التليفون'),
                  ),
                ],
              ),
            ],
          ),
          body: Column(
            children: [
              if (_client.lastError != null &&
                  _client.state == LinkState.connected)
                MaterialBanner(
                  content: Text(_client.lastError!),
                  actions: [
                    TextButton(
                      onPressed: () => setState(() => _client.lastError = null),
                      child: const Text('تمام'),
                    ),
                  ],
                ),
              Expanded(
                child: switch (_tab) {
                  0 => RecentsList(
                    rows: _rows,
                    enabled: _client.state == LinkState.connected,
                    onDial: _dial,
                    onHide: _client.hideRecents,
                  ),
                  2 => PhoneKeypad(
                    enabled: _client.state == LinkState.connected,
                    onDial: _dial,
                  ),
                  1 => ContactsList(
                    contacts: _client.contacts.merged(),
                    enabled: _client.state == LinkState.connected,
                    onDial: _dial,
                  ),
                  _ => _InboxView(client: _client),
                },
              ),
            ],
          ),
          bottomNavigationBar: GlassTabBar(
            selected: _tab,
            onSelected: (i) {
              hideNativeKeyboard();
              setState(() => _tab = i);
              if (i == 0) _client.markMissedSeen();
            },
            items: [
              GlassTabItem(
                label: 'المكالمات الأخيرة',
                symbol: 'clock.fill',
                icon: Icons.history,
                badge: _tab == 0 ? 0 : _client.recents.unseenMissed,
              ),
              const GlassTabItem(
                label: 'جهات الاتصال',
                symbol: 'person.crop.circle.fill',
                icon: Icons.contacts_outlined,
              ),
              const GlassTabItem(
                label: 'الأرقام',
                symbol: 'circle.grid.3x3.fill',
                icon: Icons.dialpad,
              ),
              GlassTabItem(
                label: 'الرسايل',
                symbol: 'message.fill',
                icon: Icons.sms_outlined,
                badge: _client.inbox.length,
              ),
            ],
          ),
        );
      },
    );
  }
}

class _StatusTitle extends StatelessWidget {
  const _StatusTitle({required this.client});
  final ClientService client;

  @override
  Widget build(BuildContext context) {
    final connected = client.state == LinkState.connected;
    final battery = client.hostBattery >= 0 ? ' · ${client.hostBattery}%' : '';
    return Row(
      children: [
        Icon(
          Icons.circle,
          size: 12,
          color: connected ? Colors.green : Colors.orange,
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            connected ? '${client.hostName}$battery' : 'بيحاول يتوصل...',
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

class _PairingView extends StatefulWidget {
  const _PairingView({required this.client, required this.onChangeRole});
  final ClientService client;
  final VoidCallback onChangeRole;

  @override
  State<_PairingView> createState() => _PairingViewState();
}

class _PairingViewState extends State<_PairingView> {
  final _address = TextEditingController();
  final _pin = TextEditingController();

  @override
  void dispose() {
    _address.dispose();
    _pin.dispose();
    super.dispose();
  }

  Future<void> _askPin(String address, String name) async {
    _pin.clear();
    final pin = await showDialog<String>(
      context: context,
      builder: (context) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          title: Text('الربط مع $name'),
          content: TextField(
            controller: _pin,
            autofocus: true,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: 'كود الربط اللي ظاهر على تليفون الخط',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, _pin.text),
              child: const Text('اربط'),
            ),
          ],
        ),
      ),
    );
    if (pin != null && pin.trim().length == 6) {
      await widget.client.pair(address, pin);
    }
  }

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Trrn · الربط'),
        actions: [
          IconButton(
            onPressed: widget.onChangeRole,
            icon: const Icon(Icons.swap_horiz),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (client.state == LinkState.wrongPin)
            Card(
              color: Theme.of(context).colorScheme.errorContainer,
              child: const ListTile(title: Text('الكود غلط. جرّب تاني.')),
            ),
          const Text(
            'وصّل التليفونين على نفس الواي فاي، أو وصّل التليفون ده بالـhotspot بتاع تليفون الخط، '
            'وافتح Trrn على تليفون الخط.',
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Text(
                'تليفونات لقيناها',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const Spacer(),
              IconButton(
                onPressed: client.discover,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          if (client.found.isEmpty)
            const ListTile(
              leading: CircularProgressIndicator(),
              title: Text('بندوّر...'),
            ),
          for (final h in client.found.values)
            Card(
              child: ListTile(
                leading: const Icon(Icons.sim_card),
                title: Text(h.name),
                subtitle: Text(h.address, textDirection: TextDirection.ltr),
                onTap: () => _askPin('${h.address}:${h.port}', h.name),
              ),
            ),
          const SizedBox(height: 24),
          Text(
            'أو اكتب العنوان بإيدك',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _address,
            textDirection: TextDirection.ltr,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: 'العنوان (مثلًا 192.168.43.1)',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: () {
              if (_address.text.trim().isNotEmpty) {
                _askPin(_address.text.trim(), _address.text.trim());
              }
            },
            child: const Text('كمّل'),
          ),
        ],
      ),
    );
  }
}

class _InboxView extends StatelessWidget {
  const _InboxView({required this.client});
  final ClientService client;

  Future<void> _compose(BuildContext context, {String to = ''}) async {
    final toCtrl = TextEditingController(text: to);
    final bodyCtrl = TextEditingController();
    final send = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (context) => Directionality(
        textDirection: TextDirection.rtl,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            16,
            16,
            MediaQuery.of(context).viewInsets.bottom + 16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: toCtrl,
                keyboardType: TextInputType.phone,
                textDirection: TextDirection.ltr,
                decoration: const InputDecoration(labelText: 'إلى'),
              ),
              TextField(
                controller: bodyCtrl,
                autofocus: to.isNotEmpty,
                minLines: 2,
                maxLines: 5,
                decoration: const InputDecoration(labelText: 'الرسالة'),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('ابعت'),
              ),
            ],
          ),
        ),
      ),
    );
    if (send != true || !context.mounted) return;
    int? subId;
    if (client.askSmsSim) {
      subId = await pickSim(context, client.sims, 'تبعت من أنهي خط؟');
      if (subId == null) return;
    }
    client.sendSms(toCtrl.text, bodyCtrl.text, subId: subId);
  }

  @override
  Widget build(BuildContext context) {
    final inset = MediaQuery.paddingOf(context).bottom;
    return Scaffold(
      floatingActionButton: Padding(
        padding: EdgeInsets.only(bottom: inset),
        child: FloatingActionButton(
          onPressed: client.state == LinkState.connected
              ? () => _compose(context)
              : null,
          child: const Icon(Icons.edit),
        ),
      ),
      body: client.inbox.isEmpty
          ? const Center(
              child: Text('الرسايل اللي توصل لتليفون الخط هتظهر هنا'),
            )
          : ListView.separated(
              padding: EdgeInsets.only(bottom: inset + 88),
              itemCount: client.inbox.length,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (context, i) {
                final SmsMessage m = client.inbox[i];
                final time =
                    '${m.time.hour.toString().padLeft(2, '0')}:${m.time.minute.toString().padLeft(2, '0')}';
                final isCode = RegExp(r'\b\d{4,8}\b')
                    .firstMatch(m.body)
                    ?.group(0);
                return ListTile(
                  leading: Icon(
                    m.outgoing ? Icons.call_made : Icons.call_received,
                  ),
                  title: Text(
                    [
                      m.outgoing ? 'إلى ${m.from}' : m.from,
                      if (client.simBadge(m.subId).isNotEmpty)
                        '· الخط ${client.simBadge(m.subId)}',
                    ].join(' '),
                    textDirection: TextDirection.ltr,
                    textAlign: TextAlign.right,
                  ),
                  subtitle: Text(m.body),
                  trailing: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(time),
                      if (isCode != null && !m.outgoing)
                        InkWell(
                          onTap: () {
                            Clipboard.setData(ClipboardData(text: isCode));
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('اتنسخ $isCode')),
                            );
                          },
                          child: const Icon(Icons.copy, size: 18),
                        ),
                    ],
                  ),
                  onTap: m.outgoing
                      ? null
                      : () => _compose(context, to: m.from),
                );
              },
            ),
    );
  }
}

class _CallView extends StatefulWidget {
  const _CallView({required this.client});
  final ClientService client;

  @override
  State<_CallView> createState() => _CallViewState();
}

class _CallViewState extends State<_CallView> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    final ringing = c.call == CallState.ringing;
    var label = ringing ? 'مكالمة جاية...' : 'المكالمة شغالة';
    if (!ringing && c.callStarted != null) {
      final d = DateTime.now().difference(c.callStarted!);
      label =
          '${d.inMinutes.toString().padLeft(2, '0')}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
    }
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: scheme.primaryContainer,
      body: SafeArea(
        child: Column(
          children: [
            const Spacer(),
            const Icon(Icons.person, size: 96),
            const SizedBox(height: 16),
            Text(
              [
                c.callNumber.isEmpty ? 'رقم مجهول' : c.nameFor(c.callNumber),
                if (c.simBadge(c.callSubId).isNotEmpty)
                  '· الخط ${c.simBadge(c.callSubId)}',
              ].join(' '),
              textDirection: TextDirection.ltr,
              style: Theme.of(context).textTheme.headlineLarge,
            ),
            const SizedBox(height: 8),
            Text(label, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text('عن طريق ${c.hostName}'),
            const Spacer(),
            if (!ringing)
              Padding(
                padding: const EdgeInsets.only(bottom: 24),
                child: FilledButton.tonalIcon(
                  onPressed: c.toggleSpeaker,
                  icon: Icon(c.speakerOn ? Icons.volume_up : Icons.volume_down),
                  label: Text(
                    c.speakerOn
                        ? 'سبيكر تليفون الخط: شغال'
                        : 'سبيكر تليفون الخط: مقفول',
                  ),
                ),
              ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                _RoundButton(
                  tint: GlassTint.red,
                  icon: Icons.call_end,
                  symbol: 'phone.down.fill',
                  label: ringing ? 'رفض' : 'قفل',
                  onTap: c.hangUp,
                ),
                if (ringing)
                  _RoundButton(
                    tint: GlassTint.green,
                    icon: Icons.call,
                    symbol: 'phone.fill',
                    label: 'رد',
                    onTap: c.answer,
                  ),
              ],
            ),
            const SizedBox(height: 48),
          ],
        ),
      ),
    );
  }
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.tint,
    required this.icon,
    required this.symbol,
    required this.label,
    required this.onTap,
  });
  final GlassTint tint;
  final IconData icon;
  final String symbol;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        GlassButton(
          round: true,
          tint: tint,
          icon: icon,
          symbol: symbol,
          label: label,
          onTap: onTap,
        ),
        const SizedBox(height: 8),
        Text(label),
      ],
    );
  }
}
