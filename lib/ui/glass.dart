import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// On iOS these widgets embed native SwiftUI views that use Apple's Liquid
/// Glass (see ios/Runner/AppDelegate.swift). On Android they use the matching
/// Material 3 widgets.
bool get useNativeGlass => Platform.isIOS;

class GlassTabItem {
  const GlassTabItem({
    required this.label,
    required this.symbol,
    required this.icon,
    this.badge = 0,
  });

  final String label;

  /// SF Symbol name used on iOS.
  final String symbol;

  /// Material icon used on Android.
  final IconData icon;
  final int badge;
}

class GlassTabBar extends StatefulWidget {
  const GlassTabBar({
    super.key,
    required this.items,
    required this.selected,
    required this.onSelected,
  });

  final List<GlassTabItem> items;
  final int selected;
  final ValueChanged<int> onSelected;

  @override
  State<GlassTabBar> createState() => _GlassTabBarState();
}

class _GlassTabBarState extends State<GlassTabBar> {
  MethodChannel? _channel;

  Map<String, Object?> get _params => {
    'selected': widget.selected,
    // iOS: the last tab is a round glass button of its own.
    'separateLast': widget.items.length > 3,
    'items': [
      for (final i in widget.items)
        {'label': i.label, 'symbol': i.symbol, 'badge': i.badge},
    ],
  };

  @override
  void didUpdateWidget(GlassTabBar old) {
    super.didUpdateWidget(old);
    _channel?.invokeMethod('update', _params);
  }

  @override
  Widget build(BuildContext context) {
    if (!useNativeGlass) {
      return NavigationBar(
        selectedIndex: widget.selected,
        onDestinationSelected: widget.onSelected,
        destinations: [
          for (final i in widget.items)
            NavigationDestination(
              icon: Badge(
                isLabelVisible: i.badge > 0,
                label: Text('${i.badge}'),
                child: Icon(i.icon),
              ),
              label: i.label,
            ),
        ],
      );
    }
    // Taller than the system's 62 pt so the icons have room, and lower than
    // the safe area (about 22 pt from the bottom edge on a Face ID iPhone).
    final bottom = MediaQuery.paddingOf(context).bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 0, 16, bottom > 0 ? bottom - 12 : 8),
      child: SizedBox(
        height: 72,
        child: UiKitView(
          viewType: 'trrn/glass-tabbar',
          // The selection bubble can be dragged across the tabs.
          gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
            Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
          },
          creationParams: _params,
          creationParamsCodec: const StandardMessageCodec(),
          onPlatformViewCreated: (id) {
            _channel = MethodChannel('trrn/glass_$id')
              ..setMethodCallHandler((call) async {
                if (call.method == 'select') {
                  widget.onSelected(call.arguments as int);
                }
              });
          },
        ),
      ),
    );
  }
}

enum GlassTint { none, green, red, accent }

class GlassButton extends StatefulWidget {
  const GlassButton({
    super.key,
    required this.label,
    required this.symbol,
    required this.icon,
    required this.onTap,
    this.tint = GlassTint.none,
    this.round = false,
    this.size = 72,
  });

  final String label;
  final String symbol;
  final IconData icon;
  final VoidCallback? onTap;
  final GlassTint tint;

  /// A round icon-only button (call controls) instead of a wide capsule.
  final bool round;
  final double size;

  @override
  State<GlassButton> createState() => _GlassButtonState();
}

class _GlassButtonState extends State<GlassButton> {
  MethodChannel? _channel;

  Map<String, Object?> get _params => {
    'label': widget.label,
    'symbol': widget.symbol,
    'tint': widget.tint.name,
    'round': widget.round,
    'enabled': widget.onTap != null,
  };

  @override
  void didUpdateWidget(GlassButton old) {
    super.didUpdateWidget(old);
    _channel?.invokeMethod('update', _params);
  }

  Color? _materialColor(ColorScheme scheme) => switch (widget.tint) {
    GlassTint.green => Colors.green,
    GlassTint.red => Colors.red,
    GlassTint.accent => scheme.primary,
    GlassTint.none => null,
  };

  @override
  Widget build(BuildContext context) {
    if (!useNativeGlass) {
      final color = _materialColor(Theme.of(context).colorScheme);
      if (widget.round) {
        return SizedBox(
          width: widget.size,
          height: widget.size,
          child: FloatingActionButton(
            heroTag: widget.label,
            backgroundColor: color,
            foregroundColor: color == null ? null : Colors.white,
            shape: const CircleBorder(),
            onPressed: widget.onTap,
            child: Icon(widget.icon, size: 32),
          ),
        );
      }
      return FilledButton.icon(
        style: color == null
            ? null
            : FilledButton.styleFrom(backgroundColor: color),
        onPressed: widget.onTap,
        icon: Icon(widget.icon),
        label: Text(widget.label),
      );
    }
    final native = UiKitView(
      viewType: 'trrn/glass-button',
      creationParams: _params,
      creationParamsCodec: const StandardMessageCodec(),
      onPlatformViewCreated: (id) {
        _channel = MethodChannel('trrn/glass_$id')
          ..setMethodCallHandler((call) async {
            if (call.method == 'tap') widget.onTap?.call();
          });
      },
    );
    return widget.round
        ? SizedBox(width: widget.size, height: widget.size, child: native)
        : SizedBox(height: 52, width: double.infinity, child: native);
  }
}
