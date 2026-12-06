import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../protocol.dart';
import '../recents.dart';
import 'glass.dart';

/// Closes the keyboard of a native text field (the contacts search), which
/// Flutter's own focus handling does not reach.
Future<void> hideNativeKeyboard() async {
  if (!useNativeGlass) return;
  try {
    await const MethodChannel('trrn/contacts').invokeMethod('hideKeyboard');
  } on PlatformException {
    // Nothing to hide.
  }
}

/// The dial pad. On iOS it is the native SwiftUI keypad with Liquid Glass
/// keys (KeypadView in ios/Runner/AppDelegate.swift); on Android a Material
/// keypad. Like the iPhone, the call button with no number typed fills in
/// [redial], the last number called, with its name ([redialName]) under it;
/// a second press calls it.
class PhoneKeypad extends StatefulWidget {
  const PhoneKeypad({
    super.key,
    required this.enabled,
    required this.onDial,
    this.redial = '',
    this.redialName = '',
  });

  final bool enabled;
  final ValueChanged<String> onDial;
  final String redial;

  /// The name for [redial] per the caller-name rule; the number itself when
  /// no contact has it.
  final String redialName;

  @override
  State<PhoneKeypad> createState() => _PhoneKeypadState();
}

class _PhoneKeypadState extends State<PhoneKeypad> {
  MethodChannel? _channel;
  String _number = '';
  double _inset = 0;

  Map<String, Object?> get _params => {
    'enabled': widget.enabled,
    'redial': widget.redial,
    'redialName': widget.redialName,
    'bottomInset': _inset,
  };

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _inset = MediaQuery.paddingOf(context).bottom;
    _channel?.invokeMethod('update', _params);
  }

  @override
  void didUpdateWidget(PhoneKeypad old) {
    super.didUpdateWidget(old);
    if (old.enabled != widget.enabled ||
        old.redial != widget.redial ||
        old.redialName != widget.redialName) {
      _channel?.invokeMethod('update', _params);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (useNativeGlass) {
      return UiKitView(
        viewType: 'trrn/keypad',
        creationParams: _params,
        creationParamsCodec: const StandardMessageCodec(),
        onPlatformViewCreated: (id) {
          _channel = MethodChannel('trrn/glass_$id')
            ..setMethodCallHandler((call) async {
              if (call.method == 'dial') widget.onDial('${call.arguments}');
            });
        },
      );
    }
    return _materialKeypad(context);
  }

  static const _keys = [
    ('1', ''),
    ('2', 'ABC'),
    ('3', 'DEF'),
    ('4', 'GHI'),
    ('5', 'JKL'),
    ('6', 'MNO'),
    ('7', 'PQRS'),
    ('8', 'TUV'),
    ('9', 'WXYZ'),
    ('*', ''),
    ('0', '+'),
    ('#', ''),
  ];

  /// The name to show under the number: only while it is the redialed one
  /// and a contact (or the call log) named it.
  String get _redialName =>
      _number.isNotEmpty &&
          _number == widget.redial &&
          widget.redialName != widget.redial
      ? widget.redialName
      : '';

  Widget _materialKeypad(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Column(
        children: [
          const Spacer(),
          SizedBox(
            height: 56,
            child: FittedBox(
              child: Text(
                _number.isEmpty ? ' ' : _number,
                style: text.displaySmall,
              ),
            ),
          ),
          // The redialed number's name, like the iPhone keypad.
          SizedBox(
            height: 24,
            child: Text(
              _redialName,
              style: text.titleMedium,
              textDirection: TextDirection.rtl,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const Spacer(),
          for (var row = 0; row < 4; row++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (final (digit, letters) in _keys.skip(row * 3).take(3))
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: SizedBox.square(
                        dimension: 76,
                        child: FilledButton.tonal(
                          style: FilledButton.styleFrom(
                            shape: const CircleBorder(),
                            padding: EdgeInsets.zero,
                          ),
                          onPressed: () => setState(() => _number += digit),
                          onLongPress: digit == '0'
                              ? () => setState(() => _number += '+')
                              : null,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(digit, style: text.headlineMedium),
                              if (letters.isNotEmpty)
                                Text(letters, style: text.labelSmall),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const SizedBox(width: 100),
                SizedBox.square(
                  dimension: 76,
                  child: FloatingActionButton(
                    heroTag: 'keypad-call',
                    shape: const CircleBorder(),
                    backgroundColor: Colors.green,
                    foregroundColor: Colors.white,
                    onPressed: !widget.enabled
                        ? null
                        : _number.isNotEmpty
                        ? () => widget.onDial(_number)
                        : widget.redial.isNotEmpty
                        ? () => setState(() => _number = widget.redial)
                        : null,
                    child: const Icon(Icons.call, size: 32),
                  ),
                ),
                SizedBox(
                  width: 100,
                  child: _number.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.backspace_outlined),
                          onPressed: () => setState(
                            () => _number = _number.substring(
                              0,
                              _number.length - 1,
                            ),
                          ),
                          onLongPress: () => setState(() => _number = ''),
                        ),
                ),
              ],
            ),
          ),
          const Spacer(),
        ],
      ),
    );
  }
}

/// The contacts list from both phones. Native SwiftUI on iOS
/// (ContactsListView in ios/Runner/AppDelegate.swift), Material on Android.
class ContactsList extends StatefulWidget {
  const ContactsList({
    super.key,
    required this.contacts,
    required this.enabled,
    required this.onDial,
  });

  final List<Contact> contacts;
  final bool enabled;
  final ValueChanged<String> onDial;

  @override
  State<ContactsList> createState() => _ContactsListState();
}

class _ContactsListState extends State<ContactsList> {
  MethodChannel? _channel;
  double _inset = 0;
  String _query = '';

  Map<String, Object?> get _params => {
    'contacts': [for (final c in widget.contacts) c.toJson()],
    'enabled': widget.enabled,
    'bottomInset': _inset,
  };

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _inset = MediaQuery.paddingOf(context).bottom;
    _channel?.invokeMethod('update', _params);
  }

  @override
  void dispose() {
    hideNativeKeyboard();
    super.dispose();
  }

  @override
  void didUpdateWidget(ContactsList old) {
    super.didUpdateWidget(old);
    if (!identical(old.contacts, widget.contacts) ||
        old.enabled != widget.enabled) {
      _channel?.invokeMethod('update', _params);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (useNativeGlass) {
      return UiKitView(
        viewType: 'trrn/contacts-list',
        creationParams: _params,
        creationParamsCodec: const StandardMessageCodec(),
        // Let the native list scroll.
        gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
          Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
        },
        onPlatformViewCreated: (id) {
          _channel = MethodChannel('trrn/glass_$id')
            ..setMethodCallHandler((call) async {
              if (call.method == 'dial') widget.onDial('${call.arguments}');
            });
        },
      );
    }
    return _materialList(context);
  }

  Widget _materialList(BuildContext context) {
    final q = _query.trim().toLowerCase();
    final digits = q.replaceAll(RegExp(r'\D'), '');
    final shown = q.isEmpty
        ? widget.contacts
        : widget.contacts
              .where(
                (c) =>
                    c.name.toLowerCase().contains(q) ||
                    (digits.isNotEmpty &&
                        c.numbers.any(
                          (n) =>
                              n.replaceAll(RegExp(r'\D'), '').contains(digits),
                        )),
              )
              .toList();
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: SearchBar(
            hintText: 'بحث',
            leading: const Icon(Icons.search),
            onChanged: (v) => setState(() => _query = v),
          ),
        ),
        Expanded(
          child: shown.isEmpty
              ? const Center(child: Text('مفيش أسماء لسه'))
              : ListView.builder(
                  padding: EdgeInsets.only(bottom: _inset + 16),
                  itemCount: shown.length,
                  itemBuilder: (context, i) {
                    final c = shown[i];
                    final letter = c.name.isEmpty ? '#' : c.name[0];
                    final header =
                        i == 0 ||
                        shown[i - 1].name.isEmpty ||
                        shown[i - 1].name[0] != letter;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (header)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                            child: Text(
                              letter.toUpperCase(),
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                        Builder(
                          builder: (tile) => ListTile(
                            leading: CircleAvatar(child: Text(letter)),
                            title: Text(c.name),
                            onTap: () => _pick(tile, c),
                          ),
                        ),
                      ],
                    );
                  },
                ),
        ),
      ],
    );
  }

  /// Offers the contact's numbers in a menu opened from the tapped row
  /// ([tile] is its context): below it, or above it near the bottom.
  Future<void> _pick(BuildContext tile, Contact c) async {
    final row = tile.findRenderObject()! as RenderBox;
    final overlay =
        Overlay.of(tile).context.findRenderObject()! as RenderBox;
    final rect = Rect.fromPoints(
      row.localToGlobal(Offset.zero, ancestor: overlay),
      row.localToGlobal(row.size.bottomRight(Offset.zero), ancestor: overlay),
    );
    final number = await showMenu<String>(
      context: tile,
      position: RelativeRect.fromRect(rect, Offset.zero & overlay.size),
      items: [
        PopupMenuItem<String>(
          enabled: false,
          child: Text(
            c.name,
            textDirection: TextDirection.rtl,
            style: Theme.of(tile).textTheme.titleMedium,
          ),
        ),
        for (final n in c.numbers)
          PopupMenuItem<String>(
            value: n,
            enabled: widget.enabled,
            child: Row(
              children: [
                const Icon(Icons.call, size: 20),
                const SizedBox(width: 12),
                Text(n, textDirection: TextDirection.ltr),
              ],
            ),
          ),
      ],
    );
    if (number != null) widget.onDial(number);
  }
}

/// One Recents row as shown: name per the caller-name rule and a subtitle.
class RecentRow {
  const RecentRow({
    required this.group,
    required this.name,
    required this.subtitle,
    this.sim = '',
  });

  final RecentGroup group;
  final String name;
  final String subtitle;

  /// The SIM badge ("1", "2"), empty with one SIM.
  final String sim;

  Map<String, Object?> toJson() => {
    'ids': group.ids,
    'name': name,
    'number': group.number,
    'subtitle': subtitle,
    'sim': sim,
    'missed': group.missed,
    'type': group.latest.type,
    'calls': [
      for (final c in group.calls)
        {
          'type': c.type,
          'ts': c.time.millisecondsSinceEpoch,
          'duration': c.duration,
        },
    ],
  };
}

/// The SIM phone's call log like the Phone app's Recents. Native SwiftUI on
/// iOS (RecentsView in ios/Runner/AppDelegate.swift), Material on Android.
class RecentsList extends StatefulWidget {
  const RecentsList({
    super.key,
    required this.rows,
    required this.enabled,
    required this.onDial,
    required this.onHide,
  });

  final List<RecentRow> rows;
  final bool enabled;
  final ValueChanged<String> onDial;
  final ValueChanged<List<int>> onHide;

  @override
  State<RecentsList> createState() => _RecentsListState();
}

class _RecentsListState extends State<RecentsList> {
  MethodChannel? _channel;
  double _inset = 0;
  bool _missedOnly = false;

  Map<String, Object?> get _params => {
    'groups': [for (final r in widget.rows) r.toJson()],
    'enabled': widget.enabled,
    'bottomInset': _inset,
  };

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _inset = MediaQuery.paddingOf(context).bottom;
    _channel?.invokeMethod('update', _params);
  }

  @override
  void didUpdateWidget(RecentsList old) {
    super.didUpdateWidget(old);
    if (!identical(old.rows, widget.rows) || old.enabled != widget.enabled) {
      _channel?.invokeMethod('update', _params);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (useNativeGlass) {
      return UiKitView(
        viewType: 'trrn/recents',
        creationParams: _params,
        creationParamsCodec: const StandardMessageCodec(),
        gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
          Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
        },
        onPlatformViewCreated: (id) {
          _channel = MethodChannel('trrn/glass_$id')
            ..setMethodCallHandler((call) async {
              switch (call.method) {
                case 'dial':
                  widget.onDial('${call.arguments}');
                case 'hide':
                  widget.onHide([
                    for (final id in call.arguments as List)
                      (id as num).toInt(),
                  ]);
              }
            });
        },
      );
    }
    return _materialList(context);
  }

  static IconData _icon(String type) => switch (type) {
    'outgoing' => Icons.call_made,
    'missed' => Icons.call_missed,
    'rejected' => Icons.call_end,
    _ => Icons.call_received,
  };

  static String _relative(DateTime t) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(t.year, t.month, t.day);
    final days = today.difference(day).inDays;
    String two(int n) => n.toString().padLeft(2, '0');
    if (days == 0) return '${two(t.hour)}:${two(t.minute)}';
    if (days == 1) return 'امبارح';
    return '${t.day}/${t.month}/${t.year}';
  }

  Widget _materialList(BuildContext context) {
    final rows = _missedOnly
        ? widget.rows.where((r) => r.group.missed).toList()
        : widget.rows;
    final error = Theme.of(context).colorScheme.error;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('الكل')),
              ButtonSegment(value: true, label: Text('الفايتة')),
            ],
            selected: {_missedOnly},
            onSelectionChanged: (v) => setState(() => _missedOnly = v.first),
          ),
        ),
        Expanded(
          child: rows.isEmpty
              ? Center(
                  child: Text(
                    _missedOnly ? 'مفيش مكالمات فايتة' : 'مفيش مكالمات لسه',
                  ),
                )
              : ListView.builder(
                  padding: EdgeInsets.only(bottom: _inset + 16),
                  itemCount: rows.length,
                  itemBuilder: (context, i) {
                    final r = rows[i];
                    final g = r.group;
                    return Dismissible(
                      key: ValueKey(g.ids.first),
                      direction: DismissDirection.endToStart,
                      background: Container(
                        color: error,
                        alignment: AlignmentDirectional.centerEnd,
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: const Icon(Icons.delete, color: Colors.white),
                      ),
                      onDismissed: (_) => widget.onHide(g.ids),
                      child: ListTile(
                        leading: Icon(_icon(g.latest.type)),
                        title: Text(
                          g.count > 1 ? '${r.name} (${g.count})' : r.name,
                          style: g.missed ? TextStyle(color: error) : null,
                        ),
                        subtitle: Text(
                          r.sim.isEmpty
                              ? r.subtitle
                              : 'الخط ${r.sim} · ${r.subtitle}',
                        ),
                        trailing: Text(_relative(g.latest.time)),
                        enabled: true,
                        onTap: widget.enabled
                            ? () => widget.onDial(g.number)
                            : null,
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
