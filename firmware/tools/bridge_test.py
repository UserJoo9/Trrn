#!/usr/bin/env python3
"""Talk to a Trrn bridge (ESP32) from a computer, to test call audio before the app.

The computer must be on the same Wi-Fi as the bridge. It finds the bridge from
its beacon, plays the caller's voice on the speakers and sends the microphone
to the call.

    pip3 install sounddevice numpy
    python3 bridge_test.py            # find the bridge automatically
    python3 bridge_test.py 192.168.43.50

Commands while running:  a = answer   h = hang up   d 0100... = dial   s = status   q = quit
Use headphones: without echo cancellation the caller will hear themselves.
"""
import json
import queue
import socket
import sys
import threading

AUDIO_PORT = 47801
BEACON_PORT = 47802
FRAME_MS = 20


def find_bridge(timeout=10.0):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("", BEACON_PORT))
    s.settimeout(timeout)
    try:
        while True:
            data, (ip, _) = s.recvfrom(256)
            if data.startswith(b"TRRN-BRIDGE"):
                print(f"found {data.decode(errors='replace')} at {ip}")
                return ip
    except socket.timeout:
        return None
    finally:
        s.close()


def main():
    try:
        import numpy as np
        import sounddevice as sd
    except ImportError:
        sys.exit("Install the audio packages first:  pip3 install sounddevice numpy")

    ip = sys.argv[1] if len(sys.argv) > 1 else find_bridge()
    if not ip:
        sys.exit("No bridge found. Check it is on the same Wi-Fi, or pass its IP address.")
    bridge = (ip, AUDIO_PORT)

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("", 0))
    sock.sendto(b"H", bridge)

    state = {"rate": 0, "stream": None}
    playback = queue.Queue(maxsize=50)

    def mic_callback(indata, frames, time_info, status):
        if state["rate"]:
            sock.sendto(b"A" + indata.tobytes(), bridge)

    def speaker_callback(outdata, frames, time_info, status):
        try:
            chunk = playback.get_nowait()
        except queue.Empty:
            outdata[:] = 0
            return
        need = frames * 2
        chunk = chunk[:need].ljust(need, b"\0")
        outdata[:] = np.frombuffer(chunk, dtype=np.int16).reshape(-1, 1)

    def open_audio(rate):
        close_audio()
        if not rate:
            return
        block = rate * FRAME_MS // 1000
        stream = sd.Stream(samplerate=rate, blocksize=block, channels=1, dtype="int16",
                           callback=lambda i, o, f, t, s: (mic_callback(i, f, t, s), speaker_callback(o, f, t, s)))
        stream.start()
        state["stream"] = stream
        print(f"[audio on, {rate} Hz]")

    def close_audio():
        if state["stream"]:
            state["stream"].stop()
            state["stream"].close()
            state["stream"] = None
            print("[audio off]")
        while not playback.empty():
            playback.get_nowait()

    def receiver():
        while True:
            data, _ = sock.recvfrom(2048)
            kind, body = data[:1], data[1:]
            if kind == b"A":
                if playback.full():
                    playback.get_nowait()  # drop the oldest frame to keep latency low
                playback.put_nowait(body)
            elif kind == b"E":
                event = json.loads(body)
                print("event:", event)
                if event.get("t") == "audio":
                    state["rate"] = event.get("rate", 0)
                    open_audio(state["rate"])
                elif event.get("t") == "status" and event.get("audio_rate"):
                    state["rate"] = event["audio_rate"]
                    open_audio(state["rate"])

    threading.Thread(target=receiver, daemon=True).start()

    def keepalive():
        while True:
            threading.Event().wait(10)
            sock.sendto(b"H", bridge)

    threading.Thread(target=keepalive, daemon=True).start()

    print("connected. a=answer h=hang up 'd <number>'=dial s=status q=quit")
    for line in sys.stdin:
        cmd = line.strip()
        if cmd == "q":
            break
        if cmd == "a":
            sock.sendto(b"CANSWER", bridge)
        elif cmd == "h":
            sock.sendto(b"CHANGUP", bridge)
        elif cmd.startswith("d "):
            sock.sendto(b"CDIAL:" + cmd[2:].strip().encode(), bridge)
        elif cmd == "s":
            sock.sendto(b"CSTATUS", bridge)
    close_audio()


if __name__ == "__main__":
    main()
