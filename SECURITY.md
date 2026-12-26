# Security policy

Trrn is a prototype. Its current security model has known weaknesses, documented in the [README](README.md#security-model-read-this): PIN pairing over a plain WebSocket, an unencrypted control channel, homemade voice encryption keyed from the 6-digit PIN, and a public fallback Wi-Fi password on the ESP32 board. Use it only on networks you control.

## Reporting a vulnerability

Please report vulnerabilities privately through GitHub's **"Report a vulnerability"** button (Security tab → Advisories) instead of opening a public issue. Include steps to reproduce and the affected version or commit.

Fixes that replace the pairing and transport with standard, reviewed cryptography (TLS or Noise, a PAKE, AEAD for voice) are very welcome as regular pull requests.
