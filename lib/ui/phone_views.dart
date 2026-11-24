import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../protocol.dart';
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
/// keypad.
class PhoneKeypad extends StatefulWidget {
  const PhoneKeypad({super.key, required this.enabled, required this.onDial});

  final bool enabled;
  final ValueChanged<String> onDial;

  @override
  State<PhoneKeypad> createState() => _PhoneKeypadState();
}

class _PhoneKeypadState extends State<PhoneKeypad> {
  MethodChannel? _channel;
  String _number = '';
  double _inset = 0;

  Map<String, Object?> get _params => {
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
  void didUpdateWidget(PhoneKeypad old) {
    super.didUpdateWidget(old);
    if (old.enabled != widget.enabled) {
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
                    onPressed: widget.enabled && _number.isNotEmpty
                        ? () => widget.onDial(_number)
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
                        ListTile(
                          leading: CircleAvatar(child: Text(letter)),
                          title: Text(c.name),
                          onTap: () => _pick(context, c),
                        ),
                      ],
                    );
                  },
                ),
        ),
      ],
    );
  }

  Future<void> _pick(BuildContext context, Contact c) async {
    final number = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => Directionality(
        textDirection: TextDirection.rtl,
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  c.name,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              for (final n in c.numbers)
                ListTile(
                  leading: const Icon(Icons.call),
                  title: Text(n, textDirection: TextDirection.ltr),
                  enabled: widget.enabled,
                  onTap: () => Navigator.pop(context, n),
                ),
            ],
          ),
        ),
      ),
    );
    if (number != null) widget.onDial(number);
  }
}
