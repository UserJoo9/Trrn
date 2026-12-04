/*
 * Trrn bridge: Wi-Fi side.
 *
 * Joins the SIM phone's hotspot (or home Wi-Fi), broadcasts a beacon so the
 * app can find it, and exchanges audio and commands with one app over UDP.
 */
#include <inttypes.h>
#include <stdio.h>
#include <string.h>

#include "esp_event.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_wifi.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/ringbuf.h"
#include "esp_coexist.h"
#include "esp_timer.h"
#include "esp_system.h"
#include "lwip/sockets.h"
#include "nvs.h"
#include "sdkconfig.h"

#include "bridge.h"

/* Max audio payload per datagram: 20 ms of 16 kHz PCM16 = 640 bytes. */
/* Largest audio payload per datagram: 40 ms of 16 kHz PCM16. The bridge
 * sends 40 ms per packet by default (25 packets/s instead of 50): the radio
 * is shared with the Bluetooth call, and every packet costs airtime no
 * matter how small. "FRAME:20" goes back to 20 ms. */
#define AUDIO_CHUNK 1280
static size_t s_chunk = AUDIO_CHUNK;

static int s_sock = -1;
static struct sockaddr_in s_peer_addr;
static volatile bool s_has_peer;
static volatile TickType_t s_last_heard;

/* Call audio for the app waits here (the Bluetooth callback must not block
 * on Wi-Fi) and is sent in 20 ms frames by its own task, each with a
 * sequence number so the app can count losses. */
static RingbufHandle_t s_up_rb;
static uint16_t s_tx_seq;
/* Send each frame twice (this one and, in the next packet, again)? Off by
 * default: it doubles Wi-Fi airtime, which the radio (shared with the
 * Bluetooth call) cannot spare. "RED:1" turns it on. */
static bool s_redundant;

/* Counters for the stats event, reset every 2 s. */
static struct {
    uint32_t tx_pkts, tx_fail, tx_overflow;
    uint32_t rx_pkts, rx_lost, rx_late, rx_recovered;
    int64_t last_rx_us;
    int max_gap_ms;
    int64_t jitter_us; /* mean deviation from 20 ms, x16 (RFC 3550 style) */
    bool seq_known;
    uint16_t next_seq;
} s_ns;

void net_reset_stats(void)
{
    memset(&s_ns, 0, sizeof(s_ns));
}

bool net_has_peer(void)
{
    return s_has_peer;
}

static void send_raw(const uint8_t *data, size_t len)
{
    if (usb_active()) {
        /* Cable to the SIM phone: everything goes there, not over Wi-Fi. */
        usb_send_packet(data, len);
        return;
    }
    if (s_sock < 0 || !s_has_peer) {
        return;
    }
    if (sendto(s_sock, data, len, 0, (struct sockaddr *)&s_peer_addr, sizeof(s_peer_addr)) < 0) {
        s_ns.tx_fail++;
    }
}

void net_send_audio(const uint8_t *pcm, size_t len)
{
    if (!s_up_rb || !(s_has_peer || usb_active())) {
        return;
    }
    if (xRingbufferSend(s_up_rb, pcm, len, 0) != pdTRUE) {
        s_ns.tx_overflow++;
    }
}

static void sender_task(void *arg)
{
    static uint8_t pkt[3 + 2 * AUDIO_CHUNK];
    static uint8_t prev[AUDIO_CHUNK];
    bool have_prev = false;
    size_t fill = 0;
    while (true) {
        size_t got = 0;
        uint8_t *data = xRingbufferReceiveUpTo(s_up_rb, &got, pdMS_TO_TICKS(100), s_chunk - fill);
        if (!data) {
            continue;
        }
        memcpy(pkt + 3 + fill, data, got);
        vRingbufferReturnItem(s_up_rb, data);
        fill += got;
        if (fill >= s_chunk) {
            pkt[0] = s_redundant ? TRRN_PKT_AUDIO_RED : TRRN_PKT_AUDIO_SEQ;
            pkt[1] = s_tx_seq & 0xff;
            pkt[2] = s_tx_seq >> 8;
            s_tx_seq++;
            if (!have_prev) {
                memset(prev, 0, sizeof(prev));
            }
            memcpy(pkt + 3 + s_chunk, prev, s_chunk);
            memcpy(prev, pkt + 3, s_chunk);
            have_prev = true;
            send_raw(pkt, 3 + (s_redundant ? 2 * s_chunk : s_chunk));
            s_ns.tx_pkts++;
            fill = 0;
        }
    }
}

/* Returns how many packets were missing right before this one, or -1 for a
 * late (out of order) packet. */
static int count_rx(const uint8_t *seq_bytes)
{
    int64_t now = esp_timer_get_time();
    s_ns.rx_pkts++;
    if (s_ns.last_rx_us) {
        int64_t gap = now - s_ns.last_rx_us;
        if (gap / 1000 > s_ns.max_gap_ms) {
            s_ns.max_gap_ms = (int)(gap / 1000);
        }
        int64_t d = gap - 20000;
        if (d < 0) {
            d = -d;
        }
        s_ns.jitter_us += d - (s_ns.jitter_us + 8) / 16;
    }
    s_ns.last_rx_us = now;
    if (seq_bytes) {
        uint16_t seq = seq_bytes[0] | (seq_bytes[1] << 8);
        if (s_ns.seq_known) {
            int16_t diff = (int16_t)(seq - s_ns.next_seq);
            if (diff < 0) {
                s_ns.rx_late++;
                return -1;
            }
            s_ns.rx_lost += diff;
            s_ns.next_seq = seq + 1;
            return diff > 1000 ? 0 : diff;
        }
        s_ns.seq_known = true;
        s_ns.next_seq = seq + 1;
    }
    return 0;
}

/* Network part of the stats as JSON members; returns the longest gap
 * between audio packets from the app (ms) in this period. */
int net_stats_json(char *out, size_t size)
{
    wifi_ap_record_t ap = {0};
    int rssi = 0;
    wifi_ps_type_t ps = WIFI_PS_NONE;
    if (!usb_wifi_stopped()) {
        rssi = esp_wifi_sta_get_ap_info(&ap) == ESP_OK ? ap.rssi : 0;
        esp_wifi_get_ps(&ps);
    }
    int gap = s_ns.max_gap_ms;
    snprintf(out, size,
             "\"tx\":%" PRIu32 ",\"tx_fail\":%" PRIu32 ",\"tx_ovf\":%" PRIu32 ",\"rx\":%" PRIu32 ",\"rx_lost\":%" PRIu32
             ",\"rx_late\":%" PRIu32 ",\"rx_fixed\":%" PRIu32 ",\"rx_gap_ms\":%d,\"rx_jit_ms\":%d,\"rssi\":%d,\"ch\":%d,\"ps\":%d",
             s_ns.tx_pkts, s_ns.tx_fail, s_ns.tx_overflow, s_ns.rx_pkts, s_ns.rx_lost, s_ns.rx_late, s_ns.rx_recovered, gap,
             (int)(s_ns.jitter_us / 16 / 1000), rssi, ap.primary, (int)ps);
    s_ns.tx_pkts = s_ns.tx_fail = s_ns.tx_overflow = s_ns.rx_pkts = s_ns.rx_lost = s_ns.rx_late = s_ns.rx_recovered = 0;
    s_ns.max_gap_ms = 0;
    return gap;
}

/* PS:NONE / PS:MIN / PS:MAX and COEX:BT / COEX:WIFI / COEX:BAL, to tune a
 * live call. */
/* Wi-Fi power save. Off by default: with modem sleep the hotspot holds
 * packets for the board until its next beacon, so audio from the app came in
 * bursts 150-800 ms apart (ping from the SIM phone: avg 86 ms, max 312 ms;
 * with it off: avg 12-16 ms, max 50-70 ms). "PS:MIN" brings it back; the
 * choice is saved (NVS "trrn"/"ps"). */
static wifi_ps_type_t saved_ps(void)
{
    uint8_t v = WIFI_PS_NONE;
    nvs_handle_t h;
    if (nvs_open("trrn", NVS_READONLY, &h) == ESP_OK) {
        nvs_get_u8(h, "ps", &v);
        nvs_close(h);
    }
    return v <= WIFI_PS_MAX_MODEM ? (wifi_ps_type_t)v : WIFI_PS_NONE;
}

static esp_err_t set_ps(wifi_ps_type_t ps)
{
    esp_err_t err = esp_wifi_set_ps(ps);
    nvs_handle_t h;
    if (err == ESP_OK && nvs_open("trrn", NVS_READWRITE, &h) == ESP_OK) {
        nvs_set_u8(h, "ps", (uint8_t)ps);
        nvs_commit(h);
        nvs_close(h);
    }
    return err;
}

const char *net_tune(const char *cmd)
{
    esp_err_t err = ESP_ERR_INVALID_ARG;
    if (strcmp(cmd, "PS:NONE") == 0) {
        err = set_ps(WIFI_PS_NONE);
    } else if (strcmp(cmd, "PS:MIN") == 0) {
        err = set_ps(WIFI_PS_MIN_MODEM);
    } else if (strcmp(cmd, "PS:MAX") == 0) {
        err = set_ps(WIFI_PS_MAX_MODEM);
    } else if (strcmp(cmd, "FRAME:20") == 0 || strcmp(cmd, "FRAME:40") == 0) {
        s_chunk = cmd[6] == '2' ? 640 : 1280;
        err = ESP_OK;
    } else if (strcmp(cmd, "RED:1") == 0 || strcmp(cmd, "RED:0") == 0) {
        s_redundant = cmd[4] == '1';
        err = ESP_OK;
    } else if (strncmp(cmd, "COEX:", 5) == 0) {
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
        esp_coex_prefer_t p = strcmp(cmd + 5, "BT") == 0     ? ESP_COEX_PREFER_BT
                              : strcmp(cmd + 5, "WIFI") == 0 ? ESP_COEX_PREFER_WIFI
                                                             : ESP_COEX_PREFER_BALANCE;
        err = esp_coex_preference_set(p);
#pragma GCC diagnostic pop
    }
    ESP_LOGI(TRRN_TAG, "%s -> %s", cmd, esp_err_to_name(err));
    return err == ESP_OK ? "OK" : esp_err_to_name(err);
}

void net_send_event(const char *json)
{
    uint8_t buf[1000];
    size_t len = strlen(json);
    if (len > sizeof(buf) - 1) {
        len = sizeof(buf) - 1;
    }
    buf[0] = TRRN_PKT_EVENT;
    memcpy(buf + 1, json, len);
    send_raw(buf, len + 1);
}

/* ---- Wi-Fi settings ---------------------------------------------------------
 * The network to join is stored in NVS (namespace "trrn", keys "ssid" and
 * "pass"). Without one, or when the stored one cannot be joined for 30 s,
 * the bridge falls back to the default from menuconfig (Trrn / trrn12345),
 * so it can always be reached again to fix the settings. */

static char s_ssid[33];
static char s_ip[16] = "";
static volatile bool s_using_fallback;
/* A network was set up: keep trying it (fix it over Bluetooth if wrong);
 * the Trrn hotspot is only the factory default. */
static bool s_has_saved;
static char s_saved_ssid[33];
/* Why the last attempt to join failed (wifi_err_reason_t), 0 when joined. */
static volatile int s_wifi_err;
/* SCAN paused joining: do not reconnect from the event handler meanwhile. */
static volatile bool s_scanning;
static volatile TickType_t s_connecting_since;

static bool load_wifi(char *ssid, size_t ssid_size, char *pass, size_t pass_size)
{
    nvs_handle_t h;
    if (nvs_open("trrn", NVS_READONLY, &h) != ESP_OK) {
        return false;
    }
    size_t a = ssid_size, b = pass_size;
    bool ok = nvs_get_str(h, "ssid", ssid, &a) == ESP_OK && nvs_get_str(h, "pass", pass, &b) == ESP_OK && ssid[0];
    nvs_close(h);
    return ok;
}

bool net_set_wifi(const char *ssid, const char *password)
{
    if (!ssid || !ssid[0] || strlen(ssid) > 32 || !password || strlen(password) > 63) {
        return false;
    }
    nvs_handle_t h;
    if (nvs_open("trrn", NVS_READWRITE, &h) != ESP_OK) {
        return false;
    }
    bool ok = nvs_set_str(h, "ssid", ssid) == ESP_OK && nvs_set_str(h, "pass", password) == ESP_OK &&
              nvs_commit(h) == ESP_OK;
    nvs_close(h);
    ESP_LOGI(TRRN_TAG, "saved Wi-Fi \"%s\"", ssid);
    return ok;
}

void net_clear_wifi(void)
{
    nvs_handle_t h;
    if (nvs_open("trrn", NVS_READWRITE, &h) == ESP_OK) {
        nvs_erase_key(h, "ssid");
        nvs_erase_key(h, "pass");
        nvs_commit(h);
        nvs_close(h);
    }
    ESP_LOGI(TRRN_TAG, "cleared the saved Wi-Fi");
}

static void apply_wifi(const char *ssid, const char *pass)
{
    wifi_config_t wc = {0};
    strlcpy((char *)wc.sta.ssid, ssid, sizeof(wc.sta.ssid));
    strlcpy((char *)wc.sta.password, pass, sizeof(wc.sta.password));
    wc.sta.listen_interval = 1;
    strlcpy(s_ssid, ssid, sizeof(s_ssid));
    esp_wifi_set_config(WIFI_IF_STA, &wc);
    s_connecting_since = xTaskGetTickCount();
    ESP_LOGI(TRRN_TAG, "joining Wi-Fi \"%s\"", ssid);
}

void net_status_json(char *out, size_t size)
{
    char bt[128];
    hfp_describe_state(bt, sizeof(bt));
    wifi_ap_record_t ap = {0};
    int rssi = esp_wifi_sta_get_ap_info(&ap) == ESP_OK ? ap.rssi : 0;
    snprintf(out, size,
             "{\"t\":\"status\",\"fw\":\"%s\",\"wifi\":\"%s\",\"ip\":\"%s\",\"fallback\":%d,\"rssi\":%d,"
             "\"wifi_err\":%d,\"up\":%lld,\"reset\":%d,%s}",
             TRRN_FW_VERSION, s_ssid, s_ip, s_using_fallback, rssi, s_wifi_err, esp_timer_get_time() / 1000000,
             (int)esp_reset_reason(), bt);
}

void net_scan_json(char *out, size_t size)
{
    wifi_scan_config_t cfg = {.show_hidden = false};
    size_t n = snprintf(out, size, "{\"t\":\"scan\",\"list\":[");
    /* A scan is refused while the station is busy trying to join: stop
     * trying for a moment (only when not connected), scan, then go on. */
    bool paused = false;
    esp_err_t err = esp_wifi_scan_start(&cfg, true);
    for (int i = 0; err != ESP_OK && i < 3; i++) {
        if (!s_ip[0]) {
            s_scanning = true;
            esp_wifi_disconnect();
            paused = true;
        }
        vTaskDelay(pdMS_TO_TICKS(400));
        err = esp_wifi_scan_start(&cfg, true);
    }
    ESP_LOGI(TRRN_TAG, "scan: %s", esp_err_to_name(err));
    if (err == ESP_OK) {
        uint16_t count = 12;
        wifi_ap_record_t recs[12];
        esp_wifi_scan_get_ap_records(&count, recs);
        for (int i = 0; i < count && n + 80 < size; i++) {
            char ssid[33] = "";
            /* JSON-safe: drop quotes and backslashes. */
            int k = 0;
            for (int j = 0; recs[i].ssid[j] && j < 32; j++) {
                char c = (char)recs[i].ssid[j];
                if (c != '"' && c != '\\' && (unsigned char)c >= 0x20) {
                    ssid[k++] = c;
                }
            }
            ssid[k] = '\0';
            n += snprintf(out + n, size - n, "%s{\"ssid\":\"%s\",\"rssi\":%d,\"ch\":%d}", i ? "," : "", ssid,
                          recs[i].rssi, recs[i].primary);
        }
    }
    snprintf(out + n, size - n, "]}");
    if (paused) {
        s_scanning = false;
        esp_wifi_connect();
    }
}

/* One packet from the app, over UDP (from = sender) or the USB cable
 * (from = NULL). buf must have room for one more byte. */
void net_handle_packet(uint8_t *buf, int n, const struct sockaddr_in *from)
{
    if (n <= 0) {
        return;
    }
    switch (buf[0]) {
    case TRRN_PKT_HELLO: {
        /* The latest app to say hello gets the audio. */
        bool first = from ? !s_has_peer : usb_take_first_hello();
        if (from) {
            s_peer_addr = *from;
            s_has_peer = true;
        }
        s_last_heard = xTaskGetTickCount();
        if (first) {
            char json[400];
            net_status_json(json, sizeof(json));
            net_send_event(json);
        }
        break;
    }
    case TRRN_PKT_AUDIO:
        s_last_heard = xTaskGetTickCount();
        count_rx(NULL);
        hfp_audio_from_peer(buf + 1, n - 1);
        break;
    case TRRN_PKT_AUDIO_SEQ:
        if (n < 3) {
            break;
        }
        s_last_heard = xTaskGetTickCount();
        if (count_rx(buf + 1) >= 0) {
            hfp_audio_from_peer(buf + 3, n - 3);
        }
        break;
    case TRRN_PKT_AUDIO_RED: {
        /* seq, this frame, the previous frame */
        if (n < 3 || (n - 3) % 2) {
            break;
        }
        s_last_heard = xTaskGetTickCount();
        int half = (n - 3) / 2;
        int missed = count_rx(buf + 1);
        if (missed < 0) {
            break;
        }
        if (missed == 1) {
            /* The one lost packet's audio is in this one. */
            hfp_audio_from_peer(buf + 3 + half, half);
            s_ns.rx_recovered++;
        }
        hfp_audio_from_peer(buf + 3, half);
        break;
    }
    case TRRN_PKT_UPDATE:
        if (!from) {
            ota_usb_packet(buf, n);
        }
        break;
    case TRRN_PKT_COMMAND: {
        s_last_heard = xTaskGetTickCount();
        buf[n] = '\0';
        /* Commands may come before any hello (e.g. Wi-Fi setup): reply to the sender. */
        if (from) {
            s_peer_addr = *from;
            s_has_peer = true;
        }
        char reply[900];
        bridge_command((const char *)buf + 1, reply, sizeof(reply));
        if (reply[0] == '{') {
            net_send_event(reply);
        } else {
            char json[980];
            snprintf(json, sizeof(json), "{\"t\":\"reply\",\"text\":\"%s\"}", reply);
            net_send_event(json);
        }
        break;
    }
    default:
        break;
    }
}

static void udp_task(void *arg)
{
    s_sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    struct sockaddr_in addr = {
        .sin_family = AF_INET,
        .sin_port = htons(TRRN_AUDIO_PORT),
        .sin_addr.s_addr = htonl(INADDR_ANY),
    };
    bind(s_sock, (struct sockaddr *)&addr, sizeof(addr));
    ESP_LOGI(TRRN_TAG, "listening on UDP %d", TRRN_AUDIO_PORT);

    static uint8_t buf[1 + 2600];
    while (true) {
        struct sockaddr_in from;
        socklen_t from_len = sizeof(from);
        int n = recvfrom(s_sock, buf, sizeof(buf) - 1, 0, (struct sockaddr *)&from, &from_len);
        if (n <= 0) {
            continue;
        }
        net_handle_packet(buf, n, &from);
    }
}

static void beacon_task(void *arg)
{
    int sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    int yes = 1;
    setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &yes, sizeof(yes));
    struct sockaddr_in dst = {
        .sin_family = AF_INET,
        .sin_port = htons(TRRN_BEACON_PORT),
        .sin_addr.s_addr = htonl(INADDR_BROADCAST),
    };
    char msg[96];
    while (true) {
        snprintf(msg, sizeof(msg), "TRRN-BRIDGE v1 %s port=%d", CONFIG_TRRN_BT_NAME, TRRN_AUDIO_PORT);
        sendto(sock, msg, strlen(msg), 0, (struct sockaddr *)&dst, sizeof(dst));
        /* Forget an app that has gone quiet for 30 s. */
        if (s_has_peer && xTaskGetTickCount() - s_last_heard > pdMS_TO_TICKS(30000)) {
            s_has_peer = false;
        }
        /* The saved network has not worked for 2 minutes (it can also be
         * fixed over Bluetooth): try the factory hotspot "Trrn" for a minute,
         * then the saved network again, and so on. */
        TickType_t waiting = xTaskGetTickCount() - s_connecting_since;
        if (s_has_saved && !s_ip[0]) {
            if (!s_using_fallback && waiting > pdMS_TO_TICKS(120000)) {
                ESP_LOGW(TRRN_TAG, "could not join \"%s\", trying the hotspot \"%s\"", s_ssid,
                         CONFIG_TRRN_WIFI_SSID);
                strlcpy(s_saved_ssid, s_ssid, sizeof(s_saved_ssid));
                s_using_fallback = true;
                apply_wifi(CONFIG_TRRN_WIFI_SSID, CONFIG_TRRN_WIFI_PASSWORD);
                esp_wifi_disconnect();
            } else if (s_using_fallback && waiting > pdMS_TO_TICKS(60000)) {
                char ssid[33], pass[64];
                if (load_wifi(ssid, sizeof(ssid), pass, sizeof(pass))) {
                    ESP_LOGI(TRRN_TAG, "trying the saved network \"%s\" again", ssid);
                    s_using_fallback = false;
                    apply_wifi(ssid, pass);
                    esp_wifi_disconnect();
                }
            }
        }
        vTaskDelay(pdMS_TO_TICKS(2000));
    }
}

static void wifi_event(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    if (base == WIFI_EVENT && (id == WIFI_EVENT_STA_START || id == WIFI_EVENT_STA_DISCONNECTED)) {
        if (id == WIFI_EVENT_STA_DISCONNECTED) {
            s_wifi_err = ((wifi_event_sta_disconnected_t *)data)->reason;
        }
        if (id == WIFI_EVENT_STA_DISCONNECTED && s_ip[0]) {
            s_ip[0] = '\0';
            s_connecting_since = xTaskGetTickCount();
        }
        if (!s_scanning) {
            esp_wifi_connect();
        }
    } else if (base == IP_EVENT && id == IP_EVENT_STA_GOT_IP) {
        ip_event_got_ip_t *ev = (ip_event_got_ip_t *)data;
        snprintf(s_ip, sizeof(s_ip), IPSTR, IP2STR(&ev->ip_info.ip));
        s_wifi_err = 0;
        ESP_LOGI(TRRN_TAG, "Wi-Fi connected to \"%s\", IP %s", s_ssid, s_ip);
    }
}

void net_start(void)
{
    ESP_ERROR_CHECK(esp_netif_init());
    ESP_ERROR_CHECK(esp_event_loop_create_default());
    esp_netif_create_default_wifi_sta();
    wifi_init_config_t cfg = WIFI_INIT_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_wifi_init(&cfg));
    ESP_ERROR_CHECK(esp_event_handler_register(WIFI_EVENT, ESP_EVENT_ANY_ID, wifi_event, NULL));
    ESP_ERROR_CHECK(esp_event_handler_register(IP_EVENT, IP_EVENT_STA_GOT_IP, wifi_event, NULL));

    ESP_ERROR_CHECK(esp_wifi_set_mode(WIFI_MODE_STA));
    char ssid[33], pass[64];
    s_has_saved = load_wifi(ssid, sizeof(ssid), pass, sizeof(pass));
    if (!s_has_saved) {
        strlcpy(ssid, CONFIG_TRRN_WIFI_SSID, sizeof(ssid));
        strlcpy(pass, CONFIG_TRRN_WIFI_PASSWORD, sizeof(pass));
        s_using_fallback = true;
    }
    apply_wifi(ssid, pass);
    ESP_ERROR_CHECK(esp_wifi_start());
    wifi_ps_type_t ps = saved_ps();
    ESP_LOGI(TRRN_TAG, "Wi-Fi power save %d: %s", ps, esp_err_to_name(esp_wifi_set_ps(ps)));

    s_up_rb = xRingbufferCreate(4096, RINGBUF_TYPE_BYTEBUF);
    xTaskCreatePinnedToCore(udp_task, "trrn_udp", 7168, NULL, 10, NULL, 1);
    xTaskCreatePinnedToCore(sender_task, "trrn_send", 3072, NULL, 11, NULL, 1);
    xTaskCreatePinnedToCore(beacon_task, "trrn_beacon", 3072, NULL, 3, NULL, 1);
}
