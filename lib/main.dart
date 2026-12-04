import 'dart:io';

import 'package:dynamic_color/dynamic_color.dart' show DynamicColorPlugin;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'client_service.dart';
import 'host_service.dart';
import 'screens/client_screen.dart';
import 'screens/host_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // On Android this also runs with no screen (after boot, or when the system
  // restarts the foreground service), so start the host server here rather
  // than from its screen.
  if (Platform.isAndroid) {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString('role') == 'host') HostService.instance.start();
  }
  // The carried phone's link also starts without a screen (iOS can launch
  // Trrn in the background for its Bluetooth wake channel).
  final prefs = await SharedPreferences.getInstance();
  if (prefs.getString('role') == 'client') ClientService.instance.init();
  // Material You: follow the wallpaper colors on Android 12+.
  Color? seed;
  if (Platform.isAndroid) {
    try {
      seed = await DynamicColorPlugin.getAccentColor();
    } catch (_) {
      seed = null;
    }
  }
  runApp(TrrnApp(seed: seed ?? const Color(0xFF1B7F5C)));
}

class TrrnApp extends StatelessWidget {
  const TrrnApp({super.key, required this.seed});

  final Color seed;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Trrn',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: seed)),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.dark,
        ),
      ),
      // The UI is Arabic, so lay it out right to left.
      builder: (context, child) =>
          Directionality(textDirection: TextDirection.rtl, child: child!),
      home: const RoleGate(),
    );
  }
}

/// Remembers whether this phone is the SIM phone (host) or the one the user
/// carries (client).
class RoleGate extends StatefulWidget {
  const RoleGate({super.key});

  @override
  State<RoleGate> createState() => _RoleGateState();
}

class _RoleGateState extends State<RoleGate> {
  String? _role;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((prefs) {
      setState(() {
        _role = prefs.getString('role');
        _loaded = true;
      });
    });
  }

  Future<void> _setRole(String? role) async {
    final prefs = await SharedPreferences.getInstance();
    if (role == null) {
      await prefs.remove('role');
    } else {
      await prefs.setString('role', role);
    }
    setState(() => _role = role);
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    void reset() => _setRole(null);
    switch (_role) {
      case 'host':
        return HostScreen(onChangeRole: reset);
      case 'client':
        return ClientScreen(onChangeRole: reset);
    }
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 24),
              Text(
                'Trrn',
                style: Theme.of(context).textTheme.displaySmall,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              const Text('التليفون ده هيعمل إيه؟', textAlign: TextAlign.center),
              const Spacer(),
              _RoleCard(
                icon: Icons.sim_card,
                title: 'تليفون الخط',
                subtitle: 'التليفون اللي فيه الشريحة. بيستقبل المكالمات والرسايل ويبعتها لتليفونك.',
                enabled: Platform.isAndroid,
                disabledNote: 'تليفون الخط لازم يكون أندرويد؛ الآيفون بيشتغل كـ "تليفوني اللي معايا".',
                onTap: () => _setRole('host'),
              ),
              const SizedBox(height: 16),
              _RoleCard(
                icon: Platform.isIOS ? Icons.phone_iphone : Icons.phone_android,
                title: 'تليفوني اللي معايا',
                subtitle: 'بيوصّلك مكالمات ورسايل تليفون الخط على الآيفون أو الأندرويد.',
                enabled: true,
                onTap: () => _setRole('client'),
              ),
              const Spacer(),
            ],
          ),
        ),
      ),
    );
  }
}

class _RoleCard extends StatelessWidget {
  const _RoleCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.enabled,
    required this.onTap,
    this.disabledNote,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool enabled;
  final String? disabledNote;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: ListTile(
        enabled: enabled,
        contentPadding: const EdgeInsets.all(16),
        leading: Icon(icon, size: 36),
        title: Text(title),
        subtitle: Text(enabled ? subtitle : (disabledNote ?? subtitle)),
        onTap: enabled ? onTap : null,
      ),
    );
  }
}
