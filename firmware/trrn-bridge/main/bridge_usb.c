/*
 * Trrn bridge: the USB cable to the SIM phone (USB OTG to the board's
 * CP2102), as an alternative to Wi-Fi.
 *
 * The board's single radio is shared between the Bluetooth call and Wi-Fi,
 * and with both busy Wi-Fi lost up to 90% of the call audio. Over the cable
 * the radio is left to Bluetooth alone: during a call Wi-Fi is switched off.
 *
 * UART0 at 921600 baud carries the same packets as UDP ('H', 'S', 'C', 'E',
 * ...) in frames: A5 5A, length (2 bytes LE), packet, CRC-8 of the packet.
 * Text lines (commands typed in a serial monitor) still work: anything
 * outside a frame is collected as a line, and the reply is printed as
 * "TRRN <reply>".
 */
#include <stdio.h>
#include <string.h>

#include "driver/uart.h"
#include "esp_log.h"
#include "esp_wifi.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "sdkconfig.h"

#include "bridge.h"

#define USB_BAUD 921600
#define USB_UART UART_NUM_0
#define FRAME_MAX 2700

static SemaphoreHandle_t s_tx_lock;
static volatile TickType_t s_last_frame;
static volatile bool s_active;
static bool s_hello_seen;
static bool s_wifi_off;
static volatile bool s_want_wifi_off;
static volatile TickType_t s_audio_closed_at;
/* Frames that arrived broken (bad CRC or length): bytes lost on the way in. */
static volatile uint32_t s_bad;

bool usb_wifi_stopped(void)
{
    return s_wifi_off;
}

uint32_t usb_take_bad(void)
{
    uint32_t b = s_bad;
    s_bad = 0;
    return b;
}

static uint8_t crc8(const uint8_t *d, size_t n)
{
    uint8_t c = 0;
    for (size_t i = 0; i < n; i++) {
        c ^= d[i];
        for (int b = 0; b < 8; b++) {
            c = (c & 0x80) ? (uint8_t)((c << 1) ^ 0x07) : (uint8_t)(c << 1);
        }
    }
    return c;
}

bool usb_active(void)
{
    return s_active;
}

bool usb_take_first_hello(void)
{
    bool first = !s_hello_seen;
    s_hello_seen = true;
    return first;
}

void usb_send_packet(const uint8_t *data, size_t len)
{
    if (len > FRAME_MAX) {
        return;
    }
    uint8_t head[4] = {0xA5, 0x5A, (uint8_t)(len & 0xff), (uint8_t)(len >> 8)};
    uint8_t crc = crc8(data, len);
    xSemaphoreTake(s_tx_lock, portMAX_DELAY);
    uart_write_bytes(USB_UART, head, sizeof(head));
    uart_write_bytes(USB_UART, data, len);
    uart_write_bytes(USB_UART, &crc, 1);
    xSemaphoreGive(s_tx_lock);
}

static void set_active(bool on)
{
    if (on == s_active) {
        return;
    }
    s_active = on;
    power_set_usb(on);
    if (on) {
        /* Log lines would land in the middle of frames: keep only errors. */
        ESP_LOGI(TRRN_TAG, "SIM phone on the USB cable");
        esp_log_level_set("*", ESP_LOG_ERROR);
    } else {
        esp_log_level_set("*", ESP_LOG_INFO);
        s_hello_seen = false;
        ESP_LOGI(TRRN_TAG, "USB cable quiet, back to Wi-Fi");
    }
}

/* Called when call audio starts and stops (from BTC_TASK): never block
 * Bluedroid on esp_wifi_stop/start; usb_task performs the switch. */
void usb_call_audio(bool open)
{
    s_want_wifi_off = open;
    if (!open) {
        s_audio_closed_at = xTaskGetTickCount();
    }
}

static void sync_wifi_state(void)
{
    bool want_off = power_want_wifi_off();
    if (want_off && !s_wifi_off) {
        s_wifi_off = esp_wifi_stop() == ESP_OK;
    } else if (!want_off && s_wifi_off) {
        /* While on the cable, wait 15 s after call close before bringing Wi-Fi
         * back so a brief SCO/HFP glitch does not cause a startup spike (unless
         * Eco is off or scan/OTA specifically requested Wi-Fi). */
        if (!s_active || !s_want_wifi_off || !power_eco() ||
            xTaskGetTickCount() - s_audio_closed_at > pdMS_TO_TICKS(15000)) {
            s_wifi_off = false;
            esp_wifi_start();
            power_sync();
        }
    }
}

static void text_line(char *line)
{
    static char reply[900];
    bridge_command(line, reply, sizeof(reply));
    xSemaphoreTake(s_tx_lock, portMAX_DELAY);
    uart_write_bytes(USB_UART, "TRRN ", 5);
    uart_write_bytes(USB_UART, reply, strlen(reply));
    uart_write_bytes(USB_UART, "\n", 1);
    xSemaphoreGive(s_tx_lock);
}

static bool install(void);

static void usb_task(void *arg)
{
    if (!install()) {
        vTaskDelete(NULL);
        return;
    }
    static uint8_t frame[FRAME_MAX + 2];
    static char line[128];
    size_t line_len = 0;
    enum { IDLE, MAGIC2, LEN1, LEN2, BODY, CRC } st = IDLE;
    size_t want = 0, got = 0;
    uint8_t chunk[256];
    while (true) {
        int n = uart_read_bytes(USB_UART, chunk, sizeof(chunk), pdMS_TO_TICKS(250));
        if (s_active && xTaskGetTickCount() - s_last_frame > pdMS_TO_TICKS(12000)) {
            set_active(false);
        }
        sync_wifi_state();
        for (int i = 0; i < n; i++) {
            uint8_t c = chunk[i];
            switch (st) {
            case IDLE:
                if (c == 0xA5) {
                    st = MAGIC2;
                } else if (c == '\r' || c == '\n') {
                    if (line_len) {
                        line[line_len] = '\0';
                        line_len = 0;
                        text_line(line);
                    }
                } else if (c >= 0x20 && line_len < sizeof(line) - 1) {
                    line[line_len++] = (char)c;
                }
                break;
            case MAGIC2:
                st = c == 0x5A ? LEN1 : IDLE;
                break;
            case LEN1:
                want = c;
                st = LEN2;
                break;
            case LEN2:
                want |= (size_t)c << 8;
                got = 0;
                st = (want > 0 && want <= FRAME_MAX) ? BODY : IDLE;
                if (st == IDLE) {
                    s_bad++;
                }
                break;
            case BODY:
                frame[got++] = c;
                if (got == want) {
                    st = CRC;
                }
                break;
            case CRC:
                st = IDLE;
                if (c == crc8(frame, want)) {
                    s_last_frame = xTaskGetTickCount();
                    set_active(true);
                    net_handle_packet(frame, (int)want, NULL);
                } else {
                    s_bad++;
                }
                break;
            }
        }
    }
}

/* Runs on core 1: the UART interrupt is attached to the core that installs
 * the driver, and core 0 is busy with the Bluetooth controller (a late
 * interrupt overflows the 128-byte receive FIFO at this speed). */
static bool install(void)
{
    uart_config_t cfg = {
        .baud_rate = USB_BAUD,
        .data_bits = UART_DATA_8_BITS,
        .parity = UART_PARITY_DISABLE,
        .stop_bits = UART_STOP_BITS_1,
        .flow_ctrl = UART_HW_FLOWCTRL_DISABLE,
        .source_clk = UART_SCLK_DEFAULT,
    };
    uart_driver_delete(USB_UART);
    if (uart_driver_install(USB_UART, 8192, 4096, 0, NULL, 0) != ESP_OK) {
        ESP_LOGW(TRRN_TAG, "USB cable link unavailable");
        return false;
    }
    uart_param_config(USB_UART, &cfg);
    /* Move bytes out of the FIFO early. */
    uart_set_rx_full_threshold(USB_UART, 64);
    uart_set_rx_timeout(USB_UART, 4);
    return true;
}

void usb_start(void)
{
    s_tx_lock = xSemaphoreCreateMutex();
    xTaskCreatePinnedToCore(usb_task, "trrn_usb", 8192, NULL, 12, NULL, 1);
}
