/// The SIM phone's SIMs and the per-SIM settings, shared by host and client.
library;

/// One active SIM on the SIM phone.
class Sim {
  const Sim({
    required this.subId,
    required this.slot,
    required this.carrier,
    required this.name,
    required this.number,
  });

  factory Sim.fromJson(Object? json) {
    final map = json is Map ? json : const {};
    return Sim(
      subId: (map['subId'] as num?)?.toInt() ?? -1,
      slot: (map['slot'] as num?)?.toInt() ?? 0,
      carrier: '${map['carrier'] ?? ''}',
      name: '${map['name'] ?? ''}',
      number: '${map['number'] ?? ''}',
    );
  }

  final int subId;
  final int slot;
  final String carrier;
  final String name;
  final String number;

  /// "1", "2": the small badge next to a call or message.
  String get badge => '${slot + 1}';

  /// "الخط 1 · Vodafone"
  String get label {
    final carrierName = name.isNotEmpty ? name : carrier;
    return carrierName.isEmpty ? 'الخط $badge' : 'الخط $badge · $carrierName';
  }

  Map<String, Object?> toJson() => {
    'subId': subId,
    'slot': slot,
    'carrier': carrier,
    'name': name,
    'number': number,
  };
}

/// Which SIM to use for new calls or messages.
abstract final class SimChoice {
  /// Let Android use its default SIM.
  static const int system = 0;

  /// Ask on the carried phone every time.
  static const int ask = -1;
  // Any positive value is a subscription id.
}

/// Settings stored on the SIM phone. Every SIM relays calls and SMS unless
/// turned off.
class SimSettings {
  SimSettings({
    Map<int, bool>? relayCalls,
    Map<int, bool>? relaySms,
    this.callSim = SimChoice.system,
    this.smsSim = SimChoice.system,
  }) : relayCalls = relayCalls ?? {},
       relaySms = relaySms ?? {};

  factory SimSettings.fromJson(Object? json) {
    final map = json is Map ? json : const {};
    Map<int, bool> flags(Object? raw) => {
      if (raw is Map)
        for (final e in raw.entries)
          if (int.tryParse('${e.key}') != null)
            int.parse('${e.key}'): e.value == true,
    };
    return SimSettings(
      relayCalls: flags(map['relayCalls']),
      relaySms: flags(map['relaySms']),
      callSim: (map['callSim'] as num?)?.toInt() ?? SimChoice.system,
      smsSim: (map['smsSim'] as num?)?.toInt() ?? SimChoice.system,
    );
  }

  final Map<int, bool> relayCalls;
  final Map<int, bool> relaySms;
  int callSim;
  int smsSim;

  /// Unknown SIM ids (or -1 when Android did not say) are relayed.
  bool callsOn(int subId) => relayCalls[subId] ?? true;
  bool smsOn(int subId) => relaySms[subId] ?? true;

  Map<String, Object?> toJson() => {
    'relayCalls': {for (final e in relayCalls.entries) '${e.key}': e.value},
    'relaySms': {for (final e in relaySms.entries) '${e.key}': e.value},
    'callSim': callSim,
    'smsSim': smsSim,
  };
}
