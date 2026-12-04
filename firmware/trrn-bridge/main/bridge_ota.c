/*
 * Trrn bridge: updates from the phone over Wi-Fi.
 *
 * The app connects to TCP port 47803 and sends one line,
 *   TRRN-OTA <size> <sha256 hex>\n
 * then the new app image (<size> bytes). The bridge writes it to the other
 * app slot while hashing it, and only when the hash matches does it make
 * that slot the boot slot and restart. Replies are lines:
 *   READY / PROGRESS <bytes> / OK / ERR <reason>.
 *
 * A new version must mark itself good (ota_mark_valid_later): if it crashes
 * or hangs before that, the bootloader goes back to the previous version.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "esp_coexist.h"
#include "esp_log.h"
#include "esp_ota_ops.h"
#include "esp_system.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "lwip/sockets.h"
#include "mbedtls/sha256.h"

#include "bridge.h"

static void reply(int sock, const char *text)
{
    send(sock, text, strlen(text), 0);
    send(sock, "\n", 1, 0);
}

static bool read_line(int sock, char *line, size_t size)
{
    size_t n = 0;
    while (n < size - 1) {
        char c;
        if (recv(sock, &c, 1, 0) != 1) {
            return false;
        }
        if (c == '\n') {
            break;
        }
        line[n++] = c;
    }
    line[n] = '\0';
    return true;
}

static void set_coex_wifi(bool prefer_wifi)
{
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
    esp_coex_preference_set(prefer_wifi ? ESP_COEX_PREFER_WIFI : ESP_COEX_PREFER_BALANCE);
#pragma GCC diagnostic pop
}

static void handle(int sock)
{
    char line[120];
    struct timeval tv = {.tv_sec = 30};
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    if (!read_line(sock, line, sizeof(line))) {
        return;
    }
    unsigned long size = 0;
    char want_hex[65] = "";
    if (sscanf(line, "TRRN-OTA %lu %64s", &size, want_hex) != 2 || strlen(want_hex) != 64) {
        reply(sock, "ERR expected TRRN-OTA <size> <sha256>");
        return;
    }
    if (hfp_call_audio_open()) {
        reply(sock, "ERR busy: a call is using the board");
        return;
    }
    const esp_partition_t *slot = esp_ota_get_next_update_partition(NULL);
    if (!slot || size == 0 || size > slot->size) {
        reply(sock, "ERR image does not fit");
        return;
    }
    esp_ota_handle_t ota;
    if (esp_ota_begin(slot, OTA_WITH_SEQUENTIAL_WRITES, &ota) != ESP_OK) {
        reply(sock, "ERR could not prepare the update slot");
        return;
    }
    ESP_LOGI(TRRN_TAG, "update: receiving %lu bytes into %s", size, slot->label);
    power_set_ota(true);
    set_coex_wifi(true);
    reply(sock, "READY");

    mbedtls_sha256_context sha;
    mbedtls_sha256_init(&sha);
    mbedtls_sha256_starts(&sha, 0);
    static uint8_t buf[4096];
    unsigned long got = 0, reported = 0;
    bool ok = true;
    while (got < size) {
        size_t want = size - got < sizeof(buf) ? size - got : sizeof(buf);
        int n = recv(sock, buf, want, 0);
        if (n <= 0) {
            ok = false;
            break;
        }
        mbedtls_sha256_update(&sha, buf, n);
        if (esp_ota_write(ota, buf, n) != ESP_OK) {
            reply(sock, "ERR flash write failed");
            ok = false;
            break;
        }
        got += n;
        if (got - reported >= 65536 || got == size) {
            char p[32];
            snprintf(p, sizeof(p), "PROGRESS %lu", got);
            reply(sock, p);
            reported = got;
        }
    }
    uint8_t digest[32];
    mbedtls_sha256_finish(&sha, digest);
    mbedtls_sha256_free(&sha);
    if (!ok) {
        esp_ota_abort(ota);
        power_set_ota(false);
        set_coex_wifi(false);
        reply(sock, "ERR transfer interrupted");
        return;
    }
    char hex[65];
    for (int i = 0; i < 32; i++) {
        sprintf(hex + i * 2, "%02x", digest[i]);
    }
    if (strcasecmp(hex, want_hex) != 0) {
        esp_ota_abort(ota);
        power_set_ota(false);
        set_coex_wifi(false);
        reply(sock, "ERR checksum mismatch");
        ESP_LOGW(TRRN_TAG, "update: checksum mismatch");
        return;
    }
    /* esp_ota_end also checks the image (header, app checksum). */
    if (esp_ota_end(ota) != ESP_OK || esp_ota_set_boot_partition(slot) != ESP_OK) {
        power_set_ota(false);
        set_coex_wifi(false);
        reply(sock, "ERR the image is not a valid bridge firmware");
        return;
    }
    reply(sock, "OK");
    ESP_LOGI(TRRN_TAG, "update: done, restarting into %s", slot->label);
    vTaskDelay(pdMS_TO_TICKS(500));
    esp_restart();
}

static void ota_task(void *arg)
{
    int srv = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    struct sockaddr_in addr = {
        .sin_family = AF_INET,
        .sin_port = htons(TRRN_OTA_PORT),
        .sin_addr.s_addr = htonl(INADDR_ANY),
    };
    int yes = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    bind(srv, (struct sockaddr *)&addr, sizeof(addr));
    listen(srv, 1);
    while (true) {
        int sock = accept(srv, NULL, NULL);
        if (sock < 0) {
            vTaskDelay(pdMS_TO_TICKS(1000));
            continue;
        }
        handle(sock);
        shutdown(sock, SHUT_RDWR);
        close(sock);
    }
}

/* A new version is kept once it has run for 20 s with Bluetooth and Wi-Fi
 * started; before that, a crash or reset goes back to the previous one. */
static void mark_valid_task(void *arg)
{
    vTaskDelay(pdMS_TO_TICKS(20000));
    esp_ota_img_states_t state;
    if (esp_ota_get_state_partition(esp_ota_get_running_partition(), &state) == ESP_OK &&
        state == ESP_OTA_IMG_PENDING_VERIFY) {
        esp_ota_mark_app_valid_cancel_rollback();
        ESP_LOGI(TRRN_TAG, "update: new version confirmed");
    }
    vTaskDelete(NULL);
}

void ota_start(void)
{
    const esp_partition_t *running = esp_ota_get_running_partition();
    ESP_LOGI(TRRN_TAG, "running from %s", running ? running->label : "?");
    xTaskCreatePinnedToCore(ota_task, "trrn_ota", 4096, NULL, 3, NULL, 1);
    xTaskCreate(mark_valid_task, "trrn_valid", 2560, NULL, 2, NULL);
}

/* ---- updates over the USB cable ----------------------------------------
 * Packet 'U' on the cable link (bridge_usb.c), one step at a time, each
 * answered with an event {"t":"ota","state":...}:
 *   'U' 'B' size (4 LE) sha256 (32)   -> ready / err
 *   'U' 'D' offset (4 LE) data        -> next (with the next offset) / err
 *   'U' 'F'                           -> ok (then restart) / err
 */
static esp_ota_handle_t s_usb_ota;
static const esp_partition_t *s_usb_slot;
static mbedtls_sha256_context s_usb_sha;
static uint32_t s_usb_size, s_usb_got;
static uint8_t s_usb_want[32];
static bool s_usb_busy;

static void ota_event(const char *state, const char *detail)
{
    char json[160];
    snprintf(json, sizeof(json), "{\"t\":\"ota\",\"state\":\"%s\",\"at\":%lu,\"detail\":\"%s\"}", state,
             (unsigned long)s_usb_got, detail);
    net_send_event(json);
}

static void usb_ota_abort(const char *why)
{
    if (s_usb_busy) {
        esp_ota_abort(s_usb_ota);
        mbedtls_sha256_free(&s_usb_sha);
    }
    s_usb_busy = false;
    power_set_ota(false);
    ota_event("err", why);
}

void ota_usb_packet(const uint8_t *p, int n)
{
    if (n < 2) {
        return;
    }
    uint8_t step = p[1];
    if (step == 'B' && n >= 2 + 4 + 32) {
        if (s_usb_busy) {
            esp_ota_abort(s_usb_ota);
            mbedtls_sha256_free(&s_usb_sha);
            s_usb_busy = false;
        }
        if (hfp_call_audio_open()) {
            ota_event("err", "busy: a call is using the board");
            return;
        }
        s_usb_size = p[2] | (p[3] << 8) | (p[4] << 16) | ((uint32_t)p[5] << 24);
        memcpy(s_usb_want, p + 6, 32);
        s_usb_got = 0;
        s_usb_slot = esp_ota_get_next_update_partition(NULL);
        if (!s_usb_slot || s_usb_size == 0 || s_usb_size > s_usb_slot->size ||
            /* Erase as the data comes (a sector at a time) instead of the
             * whole slot up front, which kept the cable silent for seconds. */
            esp_ota_begin(s_usb_slot, OTA_WITH_SEQUENTIAL_WRITES, &s_usb_ota) != ESP_OK) {
            ota_event("err", "could not prepare the update slot");
            return;
        }
        mbedtls_sha256_init(&s_usb_sha);
        mbedtls_sha256_starts(&s_usb_sha, 0);
        s_usb_busy = true;
        power_set_ota(true);
        ota_event("ready", "");
    } else if (step == 'D' && n >= 6 && s_usb_busy) {
        uint32_t off = p[2] | (p[3] << 8) | (p[4] << 16) | ((uint32_t)p[5] << 24);
        if (off != s_usb_got) {
            /* A repeat of a chunk already written, or a gap: ask for ours. */
            ota_event("next", "");
            return;
        }
        int len = n - 6;
        if (s_usb_got + len > s_usb_size) {
            usb_ota_abort("too much data");
            return;
        }
        mbedtls_sha256_update(&s_usb_sha, p + 6, len);
        if (esp_ota_write(s_usb_ota, p + 6, len) != ESP_OK) {
            usb_ota_abort("flash write failed");
            return;
        }
        s_usb_got += len;
        ota_event("next", "");
    } else if (step == 'F' && s_usb_busy) {
        uint8_t digest[32];
        mbedtls_sha256_finish(&s_usb_sha, digest);
        mbedtls_sha256_free(&s_usb_sha);
        s_usb_busy = false;
        if (s_usb_got != s_usb_size || memcmp(digest, s_usb_want, 32) != 0) {
            esp_ota_abort(s_usb_ota);
            ota_event("err", "checksum mismatch");
            return;
        }
        if (esp_ota_end(s_usb_ota) != ESP_OK || esp_ota_set_boot_partition(s_usb_slot) != ESP_OK) {
            ota_event("err", "the image is not a valid bridge firmware");
            return;
        }
        ota_event("ok", "");
        ESP_LOGE(TRRN_TAG, "update over the cable: done, restarting");
        vTaskDelay(pdMS_TO_TICKS(500));
        esp_restart();
    }
}
