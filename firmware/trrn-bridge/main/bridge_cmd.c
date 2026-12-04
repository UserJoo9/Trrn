/*
 * Trrn bridge: commands, from the app over UDP (type 'C') and from the USB
 * serial port (one command per line, 115200 baud), so the bridge can be set
 * up without Wi-Fi (e.g. from the SIM phone over a USB cable).
 */
#include <stdio.h>
#include <string.h>

#include "driver/uart.h"
#include "esp_log.h"
#include "esp_system.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "bridge.h"

static void restart_later(void *arg)
{
    vTaskDelay(pdMS_TO_TICKS(500));
    esp_restart();
}

void bridge_command(const char *cmd, char *reply, size_t size)
{
    ESP_LOGI(TRRN_TAG, "command: %.40s", strncmp(cmd, "WIFI:", 5) == 0 ? "WIFI:..." : cmd);
    strlcpy(reply, "OK", size);
    if (strcmp(cmd, "ANSWER") == 0) {
        hfp_answer();
    } else if (strcmp(cmd, "HANGUP") == 0) {
        hfp_hang_up();
    } else if (strncmp(cmd, "DIAL:", 5) == 0) {
        hfp_dial(cmd + 5);
    } else if (strcmp(cmd, "STATUS") == 0) {
        net_status_json(reply, size);
    } else if (strcmp(cmd, "WIFI:CLEAR") == 0) {
        net_clear_wifi();
        xTaskCreate(restart_later, "trrn_restart", 2048, NULL, 5, NULL);
    } else if (strncmp(cmd, "WIFI:", 5) == 0) {
        /* WIFI:<ssid>\t<password> */
        char buf[100];
        strlcpy(buf, cmd + 5, sizeof(buf));
        char *tab = strchr(buf, '\t');
        if (!tab) {
            strlcpy(reply, "ERR expected WIFI:<ssid><TAB><password>", size);
            return;
        }
        *tab = '\0';
        if (!net_set_wifi(buf, tab + 1)) {
            strlcpy(reply, "ERR invalid Wi-Fi name or password", size);
            return;
        }
        /* Restart so the new network is used from a clean start. */
        xTaskCreate(restart_later, "trrn_restart", 2048, NULL, 5, NULL);
    } else if (strcmp(cmd, "SCAN") == 0) {
        net_scan_json(reply, size);
    } else if (strcmp(cmd, "ECO:1") == 0 || strcmp(cmd, "ECO:0") == 0) {
        power_set_eco(cmd[4] == '1');
    } else if (strncmp(cmd, "PS:", 3) == 0 || strncmp(cmd, "COEX:", 5) == 0 || strncmp(cmd, "RED:", 4) == 0 || strncmp(cmd, "FRAME:", 6) == 0) {
        strlcpy(reply, net_tune(cmd), size);
    } else if (strcmp(cmd, "REBOOT") == 0) {
        xTaskCreate(restart_later, "trrn_restart", 2048, NULL, 5, NULL);
    } else {
        strlcpy(reply, "ERR unknown command", size);
    }
}

void serial_start(void)
{
    /* Text commands on the serial port are handled by bridge_usb.c. */
    usb_start();
}
