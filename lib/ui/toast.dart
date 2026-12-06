import 'dart:async';
import 'dart:ui';

import 'package:material_ui/material_ui.dart';

OverlayEntry? _current;
Completer<bool>? _currentDone;

/// A small floating toast above the tab bar, with an optional action (such
/// as undo). Completes true when the action was tapped, false when the toast
/// went away (timed out or was replaced by the next one).
Future<bool> showToast(
  BuildContext context,
  String message, {
  String? action,
  Duration duration = const Duration(seconds: 4),
}) {
  _dismissCurrent(false);
  final overlay = Overlay.of(context, rootOverlay: true);
  final done = Completer<bool>();
  late final OverlayEntry entry;
  void finish(bool acted) {
    if (done.isCompleted) return;
    done.complete(acted);
    if (identical(_current, entry)) {
      _current = null;
      _currentDone = null;
    }
    entry.remove();
  }

  entry = OverlayEntry(
    builder: (context) => _Toast(
      message: message,
      action: action,
      duration: duration,
      onAction: () => finish(true),
      onTimeout: () => finish(false),
    ),
  );
  _current = entry;
  _currentDone = done;
  overlay.insert(entry);
  return done.future;
}

void _dismissCurrent(bool acted) {
  final entry = _current;
  final done = _currentDone;
  _current = null;
  _currentDone = null;
  if (done != null && !done.isCompleted) done.complete(acted);
  entry?.remove();
}

class _Toast extends StatefulWidget {
  const _Toast({
    required this.message,
    required this.action,
    required this.duration,
    required this.onAction,
    required this.onTimeout,
  });

  final String message;
  final String? action;
  final Duration duration;
  final VoidCallback onAction;
  final VoidCallback onTimeout;

  @override
  State<_Toast> createState() => _ToastState();
}

class _ToastState extends State<_Toast> with SingleTickerProviderStateMixin {
  late final _fade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  )..forward();
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.duration, () async {
      if (!mounted) return;
      await _fade.reverse();
      widget.onTimeout();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.paddingOf(context).bottom;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = dark ? Colors.white : Colors.black;
    return Positioned(
      left: 0,
      right: 0,
      // Above the floating tab bar.
      bottom: bottom + 96,
      child: Center(
        child: FadeTransition(
          opacity: _fade,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
              child: Material(
                color: (dark ? Colors.black : Colors.white).withValues(
                  alpha: 0.6,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 10,
                  ),
                  child: Directionality(
                    textDirection: TextDirection.rtl,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          widget.message,
                          style: TextStyle(color: fg, fontSize: 15),
                        ),
                        if (widget.action != null) ...[
                          const SizedBox(width: 14),
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: widget.onAction,
                            child: Text(
                              widget.action!,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.primary,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
