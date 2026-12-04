#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define TRRN_TAG "trrn"

/* Reported in status events, so the app can tell which firmware it talks to. */
#define TRRN_FW_VERSION "1.9.4"

/* UDP port the bridge listens on. The app sends to it; the bridge replies
 * to whoever said hello last. */
#define TRRN_AUDIO_PORT 47801
/* UDP port the bridge broadcasts a beacon on, so the app can find it. */
#define TRRN_BEACON_PORT 47802
/* TCP port for firmware updates from the app (bridge_ota.c). */
#define TRRN_OTA_PORT 47803

/* Packet types (first byte of every UDP datagram). */
#define TRRN_PKT_HELLO 'H'   /* app -> bridge: register as the audio peer */
#define TRRN_PKT_AUDIO 'A'   /* both ways: PCM 16-bit little-endian mono */
/* both ways: 16-bit sequence number (little-endian), then PCM as for 'A'. */
#define TRRN_PKT_AUDIO_SEQ 'S'
/* both ways: sequence number, this 20 ms frame, then the previous one again,
 * so a single lost packet is filled in from the next one. */
#define TRRN_PKT_AUDIO_RED 'R'
/* app -> bridge over the cable: firmware update steps (bridge_ota.c). */
#define TRRN_PKT_UPDATE 'U'
#define TRRN_PKT_COMMAND 'C' /* app -> bridge: text command */
#define TRRN_PKT_EVENT 'E'   /* bridge -> app: JSON event */

/* bridge_hfp.c */
void hfp_start(void);
void hfp_answer(void);
void hfp_hang_up(void);
void hfp_dial(const char *number);
void hfp_audio_from_peer(const uint8_t *pcm, size_t len);
/* Writes the Bluetooth part of the status as JSON members (no braces). */
void hfp_describe_state(char *out, size_t size);
bool hfp_connected(void);
bool hfp_call_audio_open(void);

/* bridge_spp.c: setup commands over Bluetooth (SPP). */
void spp_start(void);

/* bridge_usb.c: the USB cable to the SIM phone (frames over UART0). */
void usb_start(void);
bool usb_active(void);
bool usb_take_first_hello(void);
void usb_send_packet(const uint8_t *data, size_t len);
void usb_call_audio(bool open);
bool usb_wifi_stopped(void);
uint32_t usb_take_bad(void);

/* bridge_net.c: one packet from the app (from = NULL for the cable). */
struct sockaddr_in;
void net_handle_packet(uint8_t *buf, int n, const struct sockaddr_in *from);

/* bridge_ota.c */
void ota_start(void);
/* An update packet ('U') from the cable link. */
void ota_usb_packet(const uint8_t *p, int n);

/* bridge_net.c */
void net_start(void);
void net_send_audio(const uint8_t *pcm, size_t len);
void net_send_event(const char *json);
bool net_has_peer(void);

/* bridge_power.c */
void power_start(void);
void power_set_eco(bool on);
bool power_eco(void);
bool power_in_call(void);
void power_set_call(bool active, bool audio_open);
void power_set_usb(bool active);
void power_set_ota(bool active);
void power_set_scan(bool active);
void power_sync(void);
bool power_want_wifi_off(void);

/* bridge_cmd.c: one place for commands from UDP and from the USB serial port:
 * ANSWER, HANGUP, DIAL:<n>, STATUS, WIFI:<ssid>\t<password>, WIFI:CLEAR, REBOOT.
 * Returns the reply (a JSON status or "OK"/"ERR ...") in reply. */
void bridge_command(const char *cmd, char *reply, size_t size);
void serial_start(void);

/* bridge_net.c */
void net_status_json(char *out, size_t size);
bool net_set_wifi(const char *ssid, const char *password);
void net_clear_wifi(void);
void net_reset_stats(void);
int net_stats_json(char *out, size_t size);
const char *net_tune(const char *cmd);
/* SCAN: nearby networks as JSON {"t":"scan","list":[{"ssid","rssi","ch"}]}. */
void net_scan_json(char *out, size_t size);
