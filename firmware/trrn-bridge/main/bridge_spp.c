/*
 * Trrn bridge: setup over Bluetooth (Serial Port Profile).
 *
 * The SIM phone is already bonded with the bridge for the call (HFP), so it
 * can also open a serial channel to it over the same Bluetooth link. That
 * channel takes the same line commands as USB and Wi-Fi (SCAN, WIFI:...,
 * STATUS, REBOOT, ...), so the board can be set up even when it is on no
 * Wi-Fi network at all. Only bonded phones get in (authenticated link).
 */
#include <string.h>

#include "esp_log.h"
#include "esp_spp_api.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/task.h"

#include "bridge.h"

typedef struct {
    uint32_t handle;
    char line[128];
} spp_line_t;

static QueueHandle_t s_lines;
static char s_buf[128];
static size_t s_len;

/* Commands run here, not in the Bluetooth callback: SCAN takes seconds. */
static void spp_task(void *arg)
{
    static char reply[900];
    spp_line_t item;
    while (true) {
        if (xQueueReceive(s_lines, &item, portMAX_DELAY) != pdTRUE) {
            continue;
        }
        bridge_command(item.line, reply, sizeof(reply));
        size_t n = strlen(reply);
        if (n < sizeof(reply) - 1) {
            reply[n++] = '\n';
        }
        esp_spp_write(item.handle, n, (uint8_t *)reply);
    }
}

static void spp_cb(esp_spp_cb_event_t event, esp_spp_cb_param_t *param)
{
    switch (event) {
    case ESP_SPP_INIT_EVT:
        esp_spp_start_srv(ESP_SPP_SEC_AUTHENTICATE, ESP_SPP_ROLE_SLAVE, 0, "Trrn setup");
        break;
    case ESP_SPP_SRV_OPEN_EVT:
        ESP_LOGI(TRRN_TAG, "setup channel open");
        s_len = 0;
        break;
    case ESP_SPP_CLOSE_EVT:
        ESP_LOGI(TRRN_TAG, "setup channel closed");
        break;
    case ESP_SPP_DATA_IND_EVT:
        for (int i = 0; i < param->data_ind.len; i++) {
            char c = (char)param->data_ind.data[i];
            if (c == '\r' || c == '\n') {
                if (s_len > 0) {
                    spp_line_t item = {.handle = param->data_ind.handle};
                    memcpy(item.line, s_buf, s_len);
                    item.line[s_len] = '\0';
                    xQueueSend(s_lines, &item, 0);
                    s_len = 0;
                }
            } else if (s_len < sizeof(s_buf) - 1) {
                s_buf[s_len++] = c;
            }
        }
        break;
    default:
        break;
    }
}

void spp_start(void)
{
    s_lines = xQueueCreate(4, sizeof(spp_line_t));
    xTaskCreatePinnedToCore(spp_task, "trrn_spp", 6144, NULL, 4, NULL, 0);
    esp_spp_register_callback(spp_cb);
    esp_spp_cfg_t cfg = {
        .mode = ESP_SPP_MODE_CB,
        .enable_l2cap_ertm = true,
        .tx_buffer_size = 0,
    };
    if (esp_spp_enhanced_init(&cfg) != ESP_OK) {
        ESP_LOGW(TRRN_TAG, "Bluetooth setup channel unavailable");
    }
}
