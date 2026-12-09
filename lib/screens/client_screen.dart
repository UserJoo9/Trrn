import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../callkit.dart';
import '../client_service.dart';
import '../protocol.dart' show isUssdCode;
import '../ui/audio_ui.dart';
import '../ui/glass.dart';
import '../ui/incall_ui.dart';
import '../ui/messages_ui.dart';
import '../ui/phone_views.dart';
import '../ui/sim_ui.dart';
import '../ui/toast.dart';
import 'recordings_screen.dart';

/// The screen on the phone the user carries.
class ClientScreen extends StatefulWidget {
  const ClientScreen({super.key, required this.onChangeRole});

  final VoidCallback onChangeRole;

  @override
  State<ClientScreen> createState() => _ClientScreenState();
}

class _ClientScreenState extends State<ClientScreen>
    with WidgetsBindingObserver {
  final _client = ClientService.instance;
  late final _inCall = NativeInCall(_client);
  // Tabs, first on the right: keypad (opens first), recents, contacts, then
  // messages.
  static const _keypadTab = 0;
  static const _recentsTab = 1;
  static const _contactsTab = 2;
  static const _messagesTab = 3;
  int _tab = _keypadTab;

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

  /// Lets the user choose how call audio travels (set on the SIM phone).
  Future<void> _pickAudioMethod() async {
    final picked = await pickAudioMethod(context, _client);
    if (picked != null) _client.setAudioMethod(picked);
  }

  /// Deletes swiped Recents rows, with a few seconds to undo before the SIM
  /// phone's call log is changed.
  Future<void> _deleteRecents(List<int> ids) async {
    await _client.hideRecents(ids);
    if (!mounted) return;
    final undone = await showToast(
      context,
      ids.length > 1 ? 'اتمسحت ${ids.length} مكالمات' : 'اتمسحت المكالمة',
      action: 'تراجع',
    );
    if (undone) {
      await _client.undoDeleteRecents(ids);
    } else {
      _client.confirmDeleteRecents(ids);
    }
  }

  /// Calls a number, asking which SIM first when the settings say so.
  /// A USSD code (like *100#) is run on the SIM phone instead of called.
  Future<void> _dial(String number) async {
    int? subId;
    if (_client.askCallSim) {
      subId = await pickSim(context, _client.sims, 'تتصل من أنهي خط؟');
      if (subId == null) return;
    }
    final ussd = isUssdCode(number);
    _client.dial(number, subId: subId);
    if (ussd && _client.ussdPending.isNotEmpty && mounted) {
      unawaited(showToast(context, 'بنبعت الكود ${number.trim()}…'));
    }
  }

  /// Shows the network's answer to a USSD code run on the SIM phone.
  void _showUssdResult(String code, bool ok, String text) {
    if (!mounted) return;
    final message = ok
        ? (text.trim().isEmpty ? 'الكود اتنفذ' : text)
        : switch (text) {
            'offline' => 'مش متوصل بتليفون الخط',
            'timeout' => 'الشبكة ما ردتش على الكود',
            'unavailable' => 'خدمة الأكواد مش متاحة على الخط ده دلوقتي',
            'network' => 'الشبكة رفضت الكود',
            _ => 'الكود ما اشتغلش ($text)',
          };
    showDialog<void>(
      context: context,
      builder: (context) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          title: Text(code, textDirection: TextDirection.ltr),
          content: SingleChildScrollView(child: Text(message)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('تمام'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _client.appInForeground = true;
    // Demo limitation: iOS suspends the app in the background, so keep it open.
    if (Platform.isIOS) WakelockPlus.enable();
    _client.onOpenMessages = _handleOpenMessages;
    _client.onUssdResult = _showUssdResult;
    _client.init().then((_) {
      if (Platform.isAndroid) _client.requestPermissions();
      _checkPendingOpenAddress();
    });
    _inCall;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _client.appInForeground = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed) {
      _client.refreshPermissions();
      _checkPendingOpenAddress();
    }
  }

  Future<void> _checkPendingOpenAddress() async {
    final addr = await _client.consumeOpenAddress();
    if (addr != null && mounted) _handleOpenMessages(addr);
  }

  void _handleOpenMessages(String address) {
    if (!mounted) return;
    setState(() => _tab = _messagesTab);
    if (address.isNotEmpty) {
      final thread = _client.messages.threadFor(address);
      openChat(
        context,
        _client,
        threadId: thread?.threadId ?? -1,
        address: address,
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _client.onOpenMessages = null;
    _client.onUssdResult = null;
    if (Platform.isIOS) WakelockPlus.disable();
    _inCall.dispose();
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
        // On the iPhone, CallKit rings for incoming calls and the native
        // in-call screen (NativeInCall) covers the call itself.
        // The iPhone shows its native in-call screen (NativeInCall).
        final showCall = !CallKit.enabled && _client.call != CallState.idle;
        if (showCall) return _CallView(client: _client);
        // Calls missed while Recents is open count as seen.
        if (_tab == _recentsTab && _client.recents.unseenMissed > 0) {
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
                onSelected: (v) async {
                  if (v == 'sims') showSimSettings(context, _client);
                  if (v == 'audio') _pickAudioMethod();
                  if (v == 'recordings') {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => RecordingsScreen(client: _client),
                      ),
                    );
                  }
                  if (v == 'forget') _client.forget();
                  if (v == 'role') {
                    await _client.stopBackground();
                    widget.onChangeRole();
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'sims', child: Text('الخطوط')),
                  PopupMenuItem(value: 'audio', child: Text('طريقة الصوت')),
                  PopupMenuItem(
                    value: 'recordings',
                    child: Text('تسجيلات المكالمات'),
                  ),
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
              if (Platform.isAndroid && _client.missingPermissions.isNotEmpty)
                MaterialBanner(
                  leading: const Icon(Icons.lock_outline),
                  content: Text(
                    'في صلاحيات ناقصة (${_client.missingPermissions.join('، ')})',
                  ),
                  actions: [
                    TextButton(
                      onPressed: _client.requestPermissions,
                      child: const Text('اسمح'),
                    ),
                  ],
                ),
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
                  _recentsTab => RecentsList(
                    rows: _rows,
                    enabled: _client.state == LinkState.connected,
                    onDial: _dial,
                    onHide: _deleteRecents,
                  ),
                  _keypadTab => PhoneKeypad(
                    enabled: _client.state == LinkState.connected,
                    redial: _client.recents.lastDialed,
                    redialName: switch (_client.recents.lastDialedCall) {
                      final c? => _client.nameForCall(c),
                      null => '',
                    },
                    onDial: _dial,
                  ),
                  _contactsTab => ContactsList(
                    contacts: _client.contacts.merged(),
                    enabled: _client.state == LinkState.connected,
                    onDial: _dial,
                  ),
                  _ => MessagesTab(client: _client),
                },
              ),
            ],
          ),
          bottomNavigationBar: GlassTabBar(
            selected: _tab,
            onSelected: (i) {
              hideNativeKeyboard();
              setState(() => _tab = i);
              if (i == _recentsTab) _client.markMissedSeen();
            },
            items: [
              const GlassTabItem(
                label: 'الأرقام',
                symbol: 'circle.grid.3x3.fill',
                icon: Icons.dialpad,
              ),
              GlassTabItem(
                label: 'المكالمات الأخيرة',
                symbol: 'clock.fill',
                icon: Icons.history,
                badge: _tab == _recentsTab ? 0 : _client.recents.unseenMissed,
              ),
              const GlassTabItem(
                label: 'جهات الاتصال',
                symbol: 'person.crop.circle.fill',
                icon: Icons.contacts_outlined,
              ),
              GlassTabItem(
                label: 'الرسايل',
                symbol: 'message.fill',
                icon: Icons.sms_outlined,
                badge: _client.messages.unreadCount,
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

class _CallView extends StatefulWidget {
  const _CallView({required this.client});
  final ClientService client;

  @override
  State<_CallView> createState() => _CallViewState();
}

class _CallViewState extends State<_CallView> {
  Timer? _tick;
  bool _showKeypad = false;
  String _dtmfSent = '';

  static const _dtmfKeys = [
    '1', '2', '3',
    '4', '5', '6',
    '7', '8', '9',
    '*', '0', '#',
  ];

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
    final displayName =
        c.callNumber.isEmpty ? 'رقم مجهول' : c.nameFor(c.callNumber);
    final showSubNumber =
        c.callNumber.isNotEmpty && displayName != c.callNumber;
    var label = ringing
        ? 'مكالمة جاية...'
        : c.connecting
        ? 'جاري الاتصال…'
        : c.held
        ? 'المكالمة على الانتظار'
        : 'المكالمة شغالة';
    if (!ringing && c.callStarted != null) {
      final d = DateTime.now().difference(c.callStarted!);
      final mmss =
          '${d.inMinutes.toString().padLeft(2, '0')}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
      label = c.held ? '$mmss · انتظار' : mmss;
    }
    final scheme = Theme.of(context).colorScheme;
    final speakerActive = c.audioStreaming ? c.localSpeaker : c.speakerOn;
    return Scaffold(
      backgroundColor: scheme.primaryContainer,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            children: [
              const SizedBox(height: 24),
              Text(
                [
                  'عن طريق ${c.hostName}',
                  if (c.simBadge(c.callSubId).isNotEmpty)
                    'الخط ${c.simBadge(c.callSubId)}',
                ].join(' · '),
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const Spacer(),
              if (!_showKeypad) ...[
                const CircleAvatar(
                  radius: 44,
                  child: Icon(Icons.person, size: 48),
                ),
                const SizedBox(height: 16),
                Text(
                  displayName,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                if (showSubNumber) ...[
                  const SizedBox(height: 4),
                  Text(
                    c.callNumber,
                    textDirection: TextDirection.ltr,
                    style: Theme.of(context).textTheme.bodyLarge,
                  ),
                ],
                const SizedBox(height: 8),
                Text(label, style: Theme.of(context).textTheme.titleMedium),
                if (c.recorder.recording) ...[
                  const SizedBox(height: 6),
                  const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.fiber_manual_record, size: 12, color: Colors.red),
                      SizedBox(width: 6),
                      Text(
                        'جاري التسجيل',
                        style: TextStyle(
                          color: Colors.red,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ],
                if (!ringing && !c.connecting && !c.audioStreaming) ...[
                  const SizedBox(height: 6),
                  const Text('الصوت على تليفون الخط'),
                ],
                const Spacer(),
                if (!ringing)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 32),
                    child: Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 20,
                      runSpacing: 16,
                      children: [
                        _CallToggle(
                          icon: c.muted ? Icons.mic_off : Icons.mic,
                          label: 'كتم',
                          active: c.muted,
                          onTap: () => c.setMute(!c.muted),
                        ),
                        _CallToggle(
                          icon: speakerActive
                              ? Icons.volume_up
                              : Icons.volume_down,
                          label: c.audioStreaming ? 'سبيكر' : 'سبيكر الخط',
                          active: speakerActive,
                          onTap: c.audioStreaming
                              ? c.toggleLocalSpeaker
                              : c.toggleSpeaker,
                        ),
                        if (c.controlsAvailable)
                          _CallToggle(
                            icon: Icons.dialpad,
                            label: 'الأرقام',
                            active: false,
                            onTap: () => setState(() => _showKeypad = true),
                          ),
                        if (c.controlsAvailable && c.canHold)
                          _CallToggle(
                            icon: c.held ? Icons.play_arrow : Icons.pause,
                            label: 'انتظار',
                            active: c.held,
                            onTap: () => c.setHold(!c.held),
                          ),
                        if (c.canRecordCall || c.recorder.recording)
                          _CallToggle(
                            icon: c.recorder.recording
                                ? Icons.stop
                                : Icons.fiber_manual_record,
                            label: c.recorder.recording ? 'بيسجل' : 'تسجيل',
                            active: c.recorder.recording,
                            activeColor: Colors.red,
                            onTap: c.toggleRecording,
                          ),
                      ],
                    ),
                  ),
              ] else ...[
                Text(
                  _dtmfSent.isEmpty ? 'لوحة الأرقام' : _dtmfSent,
                  textDirection: TextDirection.ltr,
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 16),
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: Column(
                    children: [
                      for (var row = 0; row < 4; row++)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              for (final digit
                                  in _dtmfKeys.skip(row * 3).take(3))
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                  ),
                                  child: SizedBox.square(
                                    dimension: 68,
                                    child: FilledButton.tonal(
                                      style: FilledButton.styleFrom(
                                        shape: const CircleBorder(),
                                        padding: EdgeInsets.zero,
                                      ),
                                      onPressed: () {
                                        c.sendDtmf(digit);
                                        setState(() => _dtmfSent += digit);
                                      },
                                      child: Text(
                                        digit,
                                        style: Theme.of(
                                          context,
                                        ).textTheme.headlineSmall,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                TextButton(
                  onPressed: () => setState(() => _showKeypad = false),
                  child: const Text('إخفاء الأرقام'),
                ),
                const Spacer(),
              ],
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
              const SizedBox(height: 40),
            ],
          ),
        ),
      ),
    );
  }
}

class _CallToggle extends StatelessWidget {
  const _CallToggle({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
    this.activeColor,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;
  final Color? activeColor;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = active
        ? (activeColor ?? scheme.onPrimaryContainer)
        : scheme.surface.withValues(alpha: 0.7);
    final fg = active
        ? (activeColor != null ? Colors.white : scheme.primaryContainer)
        : scheme.onSurface;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox.square(
          dimension: 60,
          child: FilledButton(
            style: FilledButton.styleFrom(
              shape: const CircleBorder(),
              padding: EdgeInsets.zero,
              backgroundColor: bg,
              foregroundColor: fg,
            ),
            onPressed: onTap,
            child: Icon(icon, size: 26),
          ),
        ),
        const SizedBox(height: 6),
        Text(label),
      ],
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
