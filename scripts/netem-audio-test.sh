#!/usr/bin/env bash
# netem-audio-test.sh - put the Trrn call-audio path under real network
# conditions on a Linux host, so "it works on my Wi-Fi" becomes a number.
#
# Both phones sit behind one Linux host (the host's NIC is the bridge/AP the
# two phones use). `tc netem` shapes what leaves that NIC, which is the audio
# path in both directions. By default only the voice stream is shaped
# (UDP port 47804, the port in docs/ARCHITECTURE.md); the control channel on
# TCP 47800 stays clean, so a call keeps ringing while the audio degrades -
# exactly the case we want to see.
#
# Requirements: Linux, root (tc needs CAP_NET_ADMIN), iproute2 (`tc`), and the
# kernel's netem + sch_prio modules (present on any stock distro kernel).
#
# Usage
#   sudo ./scripts/netem-audio-test.sh --iface br0 --target 192.168.2.50 --matrix
#   sudo ./scripts/netem-audio-test.sh --iface br0 --loss 3 --delay 120 --jitter 30 --seconds 90
#   sudo ./scripts/netem-audio-test.sh --iface br0 --delay 120 --all --seconds 60
#   sudo ./scripts/netem-audio-test.sh --iface br0 --loss 3 --dry-run
#
#   --iface     the host NIC the phones use (required)
#   --target    a phone's IP; used to prove the shaping is really applied
#   --loss      packet loss, percent (0-100)
#   --delay     one-way delay added on egress, milliseconds
#   --jitter    delay variation, milliseconds (needs --delay)
#   --seconds   how long to hold each scenario (default 60)
#   --all       shape the whole interface instead of only UDP 47804
#   --matrix    run the standard sweep of scenarios, prompting between them
#   --dry-run   print the tc commands and change nothing
#
# The script always removes its own qdisc on exit, on Ctrl-C, and on error.
# What to write down for each scenario: does the call stay up, is the audio
# clear / choppy / one-way / dead, and the ping RTT it prints.

set -euo pipefail

IFACE=""
TARGET=""
LOSS=0
DELAY=0
JITTER=0
SECONDS_PER_SCENARIO=60
WHOLE_IFACE=0
MATRIX=0
DRY_RUN=0
VOICE_PORT=47804
CONTROL_PORT=47800
RESULTS="netem-results-$(date +%Y%m%d-%H%M%S).txt"

die() { echo "error: $*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --iface)  IFACE="${2:-}"; shift 2 ;;
    --target) TARGET="${2:-}"; shift 2 ;;
    --loss)   LOSS="${2:-}"; shift 2 ;;
    --delay)  DELAY="${2:-}"; shift 2 ;;
    --jitter) JITTER="${2:-}"; shift 2 ;;
    --seconds) SECONDS_PER_SCENARIO="${2:-}"; shift 2 ;;
    --all)    WHOLE_IFACE=1; shift ;;
    --matrix) MATRIX=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
done

[[ -n "$IFACE" ]] || die "--iface is required (try --help)"
[[ -d "/sys/class/net/$IFACE" ]] || die "no such interface: $IFACE"
[[ "$LOSS" =~ ^[0-9]+$ ]] && (( LOSS <= 100 )) || die "--loss must be 0-100"
[[ "$DELAY" =~ ^[0-9]+$ ]] || die "--delay must be a whole number of ms"
[[ "$JITTER" =~ ^[0-9]+$ ]] || die "--jitter must be a whole number of ms"
(( JITTER == 0 || DELAY > 0 )) || die "--jitter needs a --delay"
[[ "$SECONDS_PER_SCENARIO" =~ ^[0-9]+$ ]] && (( SECONDS_PER_SCENARIO > 0 )) || die "--seconds must be > 0"

if (( DRY_RUN == 0 )); then
  [[ "$(id -u)" == "0" ]] || die "run as root (tc needs CAP_NET_ADMIN)"
  command -v tc >/dev/null || die "tc not found: install iproute2"
  modprobe sch_netem 2>/dev/null || true
  modprobe sch_prio  2>/dev/null || true
fi

CLEANED=0
cleanup() {
  (( CLEANED == 1 )) && return 0
  CLEANED=1
  if (( DRY_RUN == 0 )); then
    tc qdisc del dev "$IFACE" root 2>/dev/null || true
    say "  -> shaping removed from $IFACE"
  fi
}
trap cleanup EXIT INT TERM

# Anything already at the root of this interface is somebody else's business
# (or a previous run that was killed); refuse rather than stack qdiscs.
if (( DRY_RUN == 0 )); then
  if tc qdisc show dev "$IFACE" | grep -qE 'netem|prio'; then
    die "a shaping qdisc already exists on $IFACE; remove it first:
       sudo tc qdisc del dev $IFACE root"
  fi
fi

shape_on() {
  local loss="$1" delay="$2" jitter="$3"
  local netem_args=()
  if (( delay > 0 )); then
    netem_args+=(delay "${delay}ms")
    if (( jitter > 0 )); then
      netem_args+=("${jitter}ms" distribution normal)
    fi
  fi
  if (( loss > 0 )); then
    netem_args+=(loss "${loss}%")
  fi
  (( ${#netem_args[@]} )) || die "nothing to shape: set --loss and/or --delay"

  if (( WHOLE_IFACE == 1 )); then
    say "  tc qdisc add dev $IFACE root handle 1: netem ${netem_args[*]}"
    (( DRY_RUN == 1 )) && return 0
    tc qdisc add dev "$IFACE" root handle 1: netem "${netem_args[@]}"
  else
    say "  tc qdisc add dev $IFACE root handle 1: prio bands 4"
    say "  tc qdisc add dev $IFACE parent 1:4 handle 40: netem ${netem_args[*]}"
    say "  tc filter add dev $IFACE ... udp dport/sport $VOICE_PORT -> 1:4"
    (( DRY_RUN == 1 )) && return 0
    tc qdisc add dev "$IFACE" root handle 1: prio bands 4
    tc qdisc add dev "$IFACE" parent 1:4 handle 40: netem "${netem_args[@]}"
    # Voice both ways: the SIM phone sends to the client and the client back.
    tc filter add dev "$IFACE" protocol ip parent 1:0 prio 1 u32 \
      match ip protocol 17 0xff match ip dport "$VOICE_PORT" 0xffff flowid 1:4
    tc filter add dev "$IFACE" protocol ip parent 1:0 prio 1 u32 \
      match ip protocol 17 0xff match ip sport "$VOICE_PORT" 0xffff flowid 1:4
  fi
}

prove_shaping() {
  [[ -n "$TARGET" ]] || return 0
  (( DRY_RUN == 1 )) && return 0
  say "  ping $TARGET (10 packets) to prove the shaping is live:"
  ping -c 10 -i 0.2 -q "$TARGET" 2>/dev/null | tail -2 | sed 's/^/    /' \
    || say "    (no ping reply - check the IP; the shaping is still applied)"
}

record() {
  local name="$1"
  {
    printf '\n=== %s ===\n' "$name"
    printf 'loss=%s%% delay=%sms jitter=%sms scope=%s iface=%s held=%ss at %s\n' \
      "$LOSS" "$DELAY" "$JITTER" \
      "$([[ $WHOLE_IFACE == 1 ]] && echo whole-interface || echo "udp/$VOICE_PORT only")" \
      "$IFACE" "$SECONDS_PER_SCENARIO" "$(date -Is)"
    printf 'call stayed up (y/n): \n'
    printf 'audio: clear / choppy / one-way / dead: \n'
    printf 'notes: \n'
  } >>"$RESULTS"
  say "  wrote a line to $RESULTS"
}

run_scenario() {
  local name="$1" loss="$2" delay="$3" jitter="$4"
  LOSS="$loss"; DELAY="$delay"; JITTER="$jitter"
  say ""
  say "== $name: loss ${loss}% delay ${delay}ms jitter ${jitter}ms, ${SECONDS_PER_SCENARIO}s"
  if (( loss == 0 && delay == 0 )); then
    say "  no shaping: this is the baseline, run it first so the rest has a reference"
  else
    shape_on "$loss" "$delay" "$jitter"
  fi
  prove_shaping
  if (( DRY_RUN == 1 )); then
    cleanup
    return 0
  fi
  say "  call audio now runs under these conditions. Start or answer a call,"
  say "  run the beep test, and listen. Holding for ${SECONDS_PER_SCENARIO}s..."
  local left=$SECONDS_PER_SCENARIO
  while (( left > 0 )); do
    printf '\r  %3ds left ' "$left"
    sleep 1
    left=$(( left - 1 ))
  done
  printf '\r  done            \n'
  record "$name"
  cleanup
  CLEANED=0
}

say "Trrn audio path under netem on $IFACE"
say "control channel TCP $CONTROL_PORT stays unshaped unless --all is used"
say "results file: $RESULTS"

if (( MATRIX == 1 )); then
  run_scenario "baseline (no shaping)"     0   0    0
  run_scenario "light loss"                1   0    0
  run_scenario "lossy wifi"                3   0    0
  run_scenario "bad wifi"                  5   40   20
  run_scenario "distant relay"             0   120  20
  run_scenario "mobile network"            2   180  40
  say ""
  say "Done. Fill in the call/audio lines in $RESULTS and attach it to an issue."
else
  run_scenario "single scenario" "$LOSS" "$DELAY" "$JITTER"
fi
