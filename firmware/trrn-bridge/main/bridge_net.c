/*
 * Trrn bridge: Wi-Fi side.
 *
 * Joins the SIM phone's hotspot (or home Wi-Fi), broadcasts a beacon so the
 * app can find it, and exchanges audio and commands with one app over UDP.
 */
#include <string.h>

#include "esp_event.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_wifi.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "lwip/sockets.h"
#include "nvs.h"
#include "sdkconfig.h"

#include "bridge.h"

/* Max audio payload per datagram: 20 ms of 16 kHz PCM16 = 640 bytes. */
#define AUDIO_CHUNK 640

static int s_sock = -1;
static struct sockaddr_in s_peer_addr;
static volatile bool s_has_peer;
static volatile TickType_t s_last_heard;

/* Outgoing audio is gathered into 20 ms frames before it is sent. */
static uint8_t s_audio_frame[1 + AUDIO_CHUNK];
static size_t s_audio_fill;

bool net_has_peer(void)
{
    return s_has_peer;
}

static void send_raw(const uint8_t *data, size_t len)
{
    if (s_sock < 0 || !s_has_peer) {
        return;
    }
    sendto(s_sock, data, len, MSG_DONTWAIT, (struct sockaddr *)&s_peer_addr, sizeof(s_peer_addr));
}

void net_send_audio(const uint8_t *pcm, size_t len)
{
    while (len > 0) {
        size_t room = AUDIO_CHUNK - s_audio_fill;
        size_t n = len < room ? len : room;
        memcpy(s_audio_frame + 1 + s_audio_fill, pcm, n);
        s_audio_fill += n;
        pcm += n;
        len -= n;
        if (s_audio_fill == AUDIO_CHUNK) {
            s_audio_frame[0] = TRRN_PKT_AUDIO;
            send_raw(s_audio_frame, 1 + AUDIO_CHUNK);
            s_audio_fill = 0;
        }
    }
}

void net_send_event(const char *json)
{
    uint8_t buf[340];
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
    strlcpy(s_ssid, ssid, sizeof(s_ssid));
    esp_wifi_set_config(WIFI_IF_STA, &wc);
    s_connecting_since = xTaskGetTickCount();
    ESP_LOGI(TRRN_TAG, "joining Wi-Fi \"%s\"", ssid);
}

void net_status_json(char *out, size_t size)
{
    char bt[128];
    hfp_describe_state(bt, sizeof(bt));
    snprintf(out, size, "{\"t\":\"status\",\"fw\":\"%s\",\"wifi\":\"%s\",\"ip\":\"%s\",\"fallback\":%d,%s}",
             TRRN_FW_VERSION, s_ssid, s_ip, s_using_fallback, bt);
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

    static uint8_t buf[1 + 1024];
    while (true) {
        struct sockaddr_in from;
        socklen_t from_len = sizeof(from);
        int n = recvfrom(s_sock, buf, sizeof(buf) - 1, 0, (struct sockaddr *)&from, &from_len);
        if (n <= 0) {
            continue;
        }
        switch (buf[0]) {
        case TRRN_PKT_HELLO: {
            /* The latest app to say hello gets the audio. */
            bool first = !s_has_peer;
            s_peer_addr = from;
            s_has_peer = true;
            s_last_heard = xTaskGetTickCount();
            if (first) {
                char json[240];
                net_status_json(json, sizeof(json));
                net_send_event(json);
            }
            break;
        }
        case TRRN_PKT_AUDIO:
            s_last_heard = xTaskGetTickCount();
            hfp_audio_from_peer(buf + 1, n - 1);
            break;
        case TRRN_PKT_COMMAND: {
            s_last_heard = xTaskGetTickCount();
            buf[n] = '\0';
            /* Commands may come before any hello (e.g. Wi-Fi setup): reply to the sender. */
            s_peer_addr = from;
            s_has_peer = true;
            char reply[240];
            bridge_command((const char *)buf + 1, reply, sizeof(reply));
            if (reply[0] == '{') {
                net_send_event(reply);
            } else {
                char json[320];
                snprintf(json, sizeof(json), "{\"t\":\"reply\",\"text\":\"%s\"}", reply);
                net_send_event(json);
            }
            break;
        }
        default:
            break;
        }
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
        /* The saved network did not work for 30 s: use the default one. */
        if (!s_ip[0] && !s_using_fallback && xTaskGetTickCount() - s_connecting_since > pdMS_TO_TICKS(30000)) {
            char def_ssid[33], def_pass[64];
            strlcpy(def_ssid, CONFIG_TRRN_WIFI_SSID, sizeof(def_ssid));
            strlcpy(def_pass, CONFIG_TRRN_WIFI_PASSWORD, sizeof(def_pass));
            if (strcmp(s_ssid, def_ssid) != 0) {
                ESP_LOGW(TRRN_TAG, "could not join \"%s\", trying the default \"%s\"", s_ssid, def_ssid);
                s_using_fallback = true;
                apply_wifi(def_ssid, def_pass);
                esp_wifi_disconnect();
            }
        }
        vTaskDelay(pdMS_TO_TICKS(2000));
    }
}

static void wifi_event(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    if (base == WIFI_EVENT && (id == WIFI_EVENT_STA_START || id == WIFI_EVENT_STA_DISCONNECTED)) {
        if (id == WIFI_EVENT_STA_DISCONNECTED && s_ip[0]) {
            s_ip[0] = '\0';
            s_connecting_since = xTaskGetTickCount();
        }
        esp_wifi_connect();
    } else if (base == IP_EVENT && id == IP_EVENT_STA_GOT_IP) {
        ip_event_got_ip_t *ev = (ip_event_got_ip_t *)data;
        snprintf(s_ip, sizeof(s_ip), IPSTR, IP2STR(&ev->ip_info.ip));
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
    if (!load_wifi(ssid, sizeof(ssid), pass, sizeof(pass))) {
        strlcpy(ssid, CONFIG_TRRN_WIFI_SSID, sizeof(ssid));
        strlcpy(pass, CONFIG_TRRN_WIFI_PASSWORD, sizeof(pass));
        s_using_fallback = true;
    }
    apply_wifi(ssid, pass);
    ESP_ERROR_CHECK(esp_wifi_start());
    /* Modem sleep is required while Bluetooth runs alongside Wi-Fi. */
    esp_wifi_set_ps(WIFI_PS_MIN_MODEM);

    xTaskCreatePinnedToCore(udp_task, "trrn_udp", 4096, NULL, 10, NULL, 1);
    xTaskCreatePinnedToCore(beacon_task, "trrn_beacon", 3072, NULL, 3, NULL, 1);
}
