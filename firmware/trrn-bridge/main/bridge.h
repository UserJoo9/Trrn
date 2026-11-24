#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define TRRN_TAG "trrn"

/* UDP port the bridge listens on. The app sends to it; the bridge replies
 * to whoever said hello last. */
#define TRRN_AUDIO_PORT 47801
/* UDP port the bridge broadcasts a beacon on, so the app can find it. */
#define TRRN_BEACON_PORT 47802

/* Packet types (first byte of every UDP datagram). */
#define TRRN_PKT_HELLO 'H'   /* app -> bridge: register as the audio peer */
#define TRRN_PKT_AUDIO 'A'   /* both ways: PCM 16-bit little-endian mono */
#define TRRN_PKT_COMMAND 'C' /* app -> bridge: text command */
#define TRRN_PKT_EVENT 'E'   /* bridge -> app: JSON event */

/* bridge_hfp.c */
void hfp_start(void);
void hfp_answer(void);
void hfp_hang_up(void);
void hfp_dial(const char *number);
void hfp_audio_from_peer(const uint8_t *pcm, size_t len);
void hfp_describe_state(char *out, size_t size);

/* bridge_net.c */
void net_start(void);
void net_send_audio(const uint8_t *pcm, size_t len);
void net_send_event(const char *json);
bool net_has_peer(void);
