import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../client_service.dart';
import '../messages.dart';
import 'glass.dart';
import 'sim_ui.dart';

/// Initials for an avatar: the first letters of up to two words of a name,
/// or empty when there is only a number.
String initialsOf(String name, String number) {
  if (name.isEmpty || name == number) return '';
  final words = name.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
  return words.take(2).map((w) => w.characters.first.toUpperCase()).join();
}

/// The Messages tab: the SIM phone's conversations. Native SwiftUI on the
/// iPhone (MessagesListView in ios/Runner/AppDelegate.swift), Material on
/// Android.
class MessagesTab extends StatefulWidget {
  const MessagesTab({super.key, required this.client});
  final ClientService client;

  @override
  State<MessagesTab> createState() => _MessagesTabState();
}

class _MessagesTabState extends State<MessagesTab> {
  MethodChannel? _channel;
  String _sent = '';

  ClientService get client => widget.client;

  Map<String, Object?> get _params {
    final inset = MediaQuery.paddingOf(context).bottom;
    return {
      'threads': [
        for (final t in client.messages.threads)
          {
            'threadId': t.threadId,
            'address': t.address,
            'name': client.nameFor(t.address),
            'initials': initialsOf(client.nameFor(t.address), t.address),
            'preview': t.outgoing ? 'إنت: ${t.body}' : t.body,
            'ts': t.time.millisecondsSinceEpoch,
            'unread': client.messages.isUnread(t),
            'sim': client.simBadge(t.subId),
          },
      ],
      'bottomInset': inset,
    };
  }

  void _push() {
    if (_channel == null) return;
    final params = _params;
    final json = jsonEncode(params);
    if (json == _sent) return;
    _sent = json;
    _channel!.invokeMethod('update', params);
  }

  @override
  void initState() {
    super.initState();
    client.addListener(_push);
  }

  @override
  void dispose() {
    client.removeListener(_push);
    hideNativeKeyboardOfList();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (useNativeGlass) {
      return UiKitView(
        viewType: 'trrn/messages-list',
        creationParams: _params,
        creationParamsCodec: const StandardMessageCodec(),
        gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
          Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
        },
        onPlatformViewCreated: (id) {
          _channel = MethodChannel('trrn/glass_$id')
            ..setMethodCallHandler((call) async {
              final args = call.arguments;
              switch (call.method) {
                case 'open':
                  final map = args as Map;
                  openChat(
                    context,
                    client,
                    threadId: (map['threadId'] as num).toInt(),
                    address: '${map['address']}',
                  );
                case 'compose':
                  openChat(context, client, compose: true);
                case 'markRead':
                  client.markThreadRead((args as num).toInt());
                case 'hide':
                  client.hideThread((args as num).toInt());
              }
            });
        },
      );
    }
    return _MaterialThreads(client: client);
  }
}

/// Closes the keyboard of the native search field.
Future<void> hideNativeKeyboardOfList() async {
  if (!useNativeGlass) return;
  try {
    await const MethodChannel('trrn/contacts').invokeMethod('hideKeyboard');
  } on PlatformException {
    // Nothing to hide.
  }
}

/// Opens a conversation (or a new message with [compose]): the native chat
/// on the iPhone, a Material page on Android.
Future<void> openChat(
  BuildContext context,
  ClientService client, {
  int threadId = -1,
  String address = '',
  bool compose = false,
}) async {
  if (!compose) await client.openThread(threadId, address);
  if (useNativeGlass) {
    _NativeChat(client).open(compose: compose);
    return;
  }
  if (!context.mounted) return;
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => _ChatPage(client: client, compose: compose),
    ),
  );
  client.closeThread();
}

Map<String, Object?> _messageJson(Sms m) => {
  'key': m.key,
  'error': m.error,
  'body': m.body,
  'ts': m.time.millisecondsSinceEpoch,
  'outgoing': m.outgoing,
  'status': m.status,
  'ref': m.ref,
  'otp': m.outgoing ? '' : (otpIn(m.body) ?? ''),
};

/// Keeps the native chat in step with [ClientService] while it is open.
class _NativeChat {
  _NativeChat(this.client);

  static const _channel = MethodChannel('trrn/chat');
  static _NativeChat? _current;

  final ClientService client;
  String _sent = '';

  Map<String, Object?> _payload() {
    final address = client.openAddress.isNotEmpty
        ? client.openAddress
        : (client.messages.threads
                  .where((t) => t.threadId == client.openThreadId)
                  .firstOrNull
                  ?.address ??
              '');
    final name = address.isEmpty ? '' : client.nameFor(address);
    final list = client.messages.messagesFor(client.openThreadId, address);
    return {
      'address': address,
      'name': name == address ? '' : name,
      'initials': initialsOf(name, address),
      'messages': [for (final m in list) _messageJson(m)],
      'more': client.messages.hasMore(client.openThreadId),
      'canSend': client.state == LinkState.connected,
      'askSim': client.askSmsSim,
      'sims': [
        for (final s in client.sims)
          {'subId': s.subId, 'label': s.label, 'badge': s.badge},
      ],
    };
  }

  void open({required bool compose}) {
    _current?._detach();
    _current = this;
    _channel.setMethodCallHandler(_handle);
    client.addListener(_push);
    final payload = _payload();
    if (compose) {
      payload['compose'] = true;
      payload['address'] = '';
      payload['contacts'] = [
        for (final c in client.contacts.merged()) c.toJson(),
      ];
    }
    _sent = jsonEncode(payload);
    _channel.invokeMethod('open', payload);
  }

  void _push() {
    final payload = _payload();
    final json = jsonEncode(payload);
    if (json == _sent) return;
    _sent = json;
    _channel.invokeMethod('update', payload);
  }

  void _detach() {
    client.removeListener(_push);
    if (_current == this) _current = null;
  }

  Future<void> _handle(MethodCall call) async {
    final args = call.arguments;
    switch (call.method) {
      case 'send':
        final map = args as Map;
        client.sendSms(
          '${map['address']}',
          '${map['body']}',
          subId: (map['subId'] as num?)?.toInt(),
        );
      case 'retry':
        client.retryMessage('$args');
      case 'loadMore':
        client.loadOlder();
      case 'select':
        await client.openThread(-1, '$args');
      case 'closed':
        _detach();
        client.closeThread();
    }
  }
}

// MARK: Android

class _MaterialThreads extends StatelessWidget {
  const _MaterialThreads({required this.client});
  final ClientService client;

  @override
  Widget build(BuildContext context) {
    final threads = client.messages.threads;
    final inset = MediaQuery.paddingOf(context).bottom;
    return Scaffold(
      floatingActionButton: Padding(
        padding: EdgeInsets.only(bottom: inset),
        child: FloatingActionButton.extended(
          onPressed: () => openChat(context, client, compose: true),
          icon: const Icon(Icons.edit_outlined),
          label: const Text('رسالة جديدة'),
        ),
      ),
      body: threads.isEmpty
          ? const Center(child: Text('مفيش رسايل لسه'))
          : ListView.builder(
              padding: EdgeInsets.only(bottom: inset + 88),
              itemCount: threads.length,
              itemBuilder: (context, i) {
                final t = threads[i];
                final name = client.nameFor(t.address);
                final unread = client.messages.isUnread(t);
                final initials = initialsOf(name, t.address);
                return Dismissible(
                  key: ValueKey(t.threadId),
                  direction: DismissDirection.endToStart,
                  background: Container(
                    color: Theme.of(context).colorScheme.surfaceContainerHigh,
                    alignment: AlignmentDirectional.centerEnd,
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: const Icon(Icons.visibility_off_outlined),
                  ),
                  onDismissed: (_) => client.hideThread(t.threadId),
                  child: ListTile(
                    leading: CircleAvatar(
                      child: initials.isEmpty
                          ? const Icon(Icons.person)
                          : Text(initials),
                    ),
                    title: Text(
                      [
                        name,
                        if (client.simBadge(t.subId).isNotEmpty)
                          '· ${client.simBadge(t.subId)}',
                      ].join(' '),
                      style: unread
                          ? const TextStyle(fontWeight: FontWeight.bold)
                          : null,
                    ),
                    subtitle: Text(
                      t.outgoing ? 'إنت: ${t.body}' : t.body,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(_shortTime(t.time)),
                        if (unread)
                          Icon(
                            Icons.circle,
                            size: 10,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                      ],
                    ),
                    onTap: () => openChat(
                      context,
                      client,
                      threadId: t.threadId,
                      address: t.address,
                    ),
                  ),
                );
              },
            ),
    );
  }
}

String _shortTime(DateTime t) {
  final now = DateTime.now();
  String two(int n) => n.toString().padLeft(2, '0');
  if (t.year == now.year && t.month == now.month && t.day == now.day) {
    return '${two(t.hour)}:${two(t.minute)}';
  }
  return '${t.day}/${t.month}';
}

class _ChatPage extends StatefulWidget {
  const _ChatPage({required this.client, required this.compose});
  final ClientService client;
  final bool compose;

  @override
  State<_ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<_ChatPage> {
  final _text = TextEditingController();
  final _to = TextEditingController();
  String _address = '';

  ClientService get client => widget.client;

  @override
  void initState() {
    super.initState();
    _address = client.openAddress;
    if (_address.isEmpty) {
      _address =
          client.messages.threads
              .where((t) => t.threadId == client.openThreadId)
              .firstOrNull
              ?.address ??
          '';
    }
  }

  @override
  void dispose() {
    _text.dispose();
    _to.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final body = _text.text;
    if (body.trim().isEmpty || _address.isEmpty) return;
    int? subId;
    if (client.askSmsSim) {
      subId = await pickSim(context, client.sims, 'تبعت من أنهي خط؟');
      if (subId == null) return;
    }
    client.sendSms(_address, body, subId: subId);
    _text.clear();
  }

  Future<void> _choose(String number) async {
    setState(() => _address = number);
    await client.openThread(-1, number);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: client,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final name = _address.isEmpty ? '' : client.nameFor(_address);
        final list = client.messages.messagesFor(client.openThreadId, _address);
        return Scaffold(
          appBar: AppBar(title: Text(_address.isEmpty ? 'رسالة جديدة' : name)),
          body: Column(
            children: [
              if (_address.isEmpty) ...[
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: TextField(
                    controller: _to,
                    autofocus: true,
                    decoration: const InputDecoration(
                      prefixText: 'إلى: ',
                      hintText: 'اسم أو رقم',
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (_) => setState(() {}),
                    onSubmitted: (v) {
                      final digits = v.replaceAll(RegExp(r'[^\d+]'), '');
                      if (digits.length >= 3) _choose(digits);
                    },
                  ),
                ),
                Expanded(child: _suggestions()),
              ] else
                Expanded(
                  child: ListView.builder(
                    reverse: true,
                    padding: const EdgeInsets.all(12),
                    itemCount:
                        list.length +
                        (client.messages.hasMore(client.openThreadId) ? 1 : 0),
                    itemBuilder: (context, i) {
                      if (i == list.length) {
                        return TextButton(
                          onPressed: client.loadOlder,
                          child: const Text('رسايل أقدم'),
                        );
                      }
                      return _bubble(context, list[list.length - 1 - i]);
                    },
                  ),
                ),
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _text,
                          minLines: 1,
                          maxLines: 5,
                          onChanged: (_) => setState(() {}),
                          decoration: InputDecoration(
                            hintText: 'رسالة نصية',
                            filled: true,
                            fillColor: scheme.surfaceContainerHigh,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(24),
                              borderSide: BorderSide.none,
                            ),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 10,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filled(
                        onPressed:
                            _address.isEmpty ||
                                _text.text.trim().isEmpty ||
                                client.state != LinkState.connected
                            ? null
                            : _send,
                        icon: const Icon(Icons.send),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _suggestions() {
    final q = _to.text.trim().toLowerCase();
    final digits = q.replaceAll(RegExp(r'[^\d+]'), '');
    if (q.isEmpty) return const SizedBox.shrink();
    final rows = <(String, String)>[];
    for (final c in client.contacts.merged()) {
      final nameHit = c.name.toLowerCase().contains(q);
      for (final n in c.numbers) {
        if (nameHit ||
            (digits.isNotEmpty &&
                n.replaceAll(RegExp(r'\D'), '').contains(digits))) {
          rows.add((c.name, n));
        }
      }
      if (rows.length > 40) break;
    }
    return ListView(
      children: [
        if (digits.length >= 3)
          ListTile(
            leading: const Icon(Icons.dialpad),
            title: Text('إلى $digits', textDirection: TextDirection.ltr),
            onTap: () => _choose(digits),
          ),
        for (final (name, number) in rows)
          ListTile(
            leading: const Icon(Icons.person_outline),
            title: Text(name),
            subtitle: Text(number, textDirection: TextDirection.ltr),
            onTap: () => _choose(number),
          ),
      ],
    );
  }

  Widget _bubble(BuildContext context, Sms m) {
    final scheme = Theme.of(context).colorScheme;
    final otp = m.outgoing ? null : otpIn(m.body);
    return Align(
      alignment: m.outgoing
          ? AlignmentDirectional.centerEnd
          : AlignmentDirectional.centerStart,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.78,
        ),
        child: Column(
          crossAxisAlignment: m.outgoing
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          children: [
            GestureDetector(
              onLongPress: () {
                Clipboard.setData(ClipboardData(text: m.body));
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('اتنسخت')));
              },
              child: Container(
                margin: const EdgeInsets.symmetric(vertical: 2),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: m.outgoing
                      ? scheme.primary
                      : scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  m.body,
                  style: TextStyle(
                    color: m.outgoing ? scheme.onPrimary : scheme.onSurface,
                  ),
                ),
              ),
            ),
            if (otp != null)
              ActionChip(
                avatar: const Icon(Icons.copy, size: 16),
                label: Text('نسخ الكود $otp'),
                onPressed: () => Clipboard.setData(ClipboardData(text: otp)),
              ),
            if (m.outgoing && m.status == 'failed')
              TextButton.icon(
                onPressed: () => client.retryMessage(m.key),
                icon: Icon(Icons.error_outline, color: scheme.error),
                label: Text(
                  m.error.isEmpty
                      ? 'ما اتبعتتش · ابعت تاني'
                      : 'ما اتبعتتش (${m.error}) · ابعت تاني',
                  style: TextStyle(color: scheme.error),
                ),
              )
            else if (m.outgoing && m.status == 'sending')
              Text('بتتبعت...', style: Theme.of(context).textTheme.labelSmall),
          ],
        ),
      ),
    );
  }
}
