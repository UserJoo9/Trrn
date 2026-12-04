/*
 * Trrn bridge firmware (Phase 0: audio test).
 *
 * Pairs with the SIM phone as a Bluetooth hands-free device and relays call
 * audio and call control to the Trrn app over Wi-Fi (UDP).
 */
#include "esp_log.h"
#include "nvs_flash.h"

#include "bridge.h"

void app_main(void)
{
    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES || ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_ERROR_CHECK(nvs_flash_erase());
        ret = nvs_flash_init();
    }
    ESP_ERROR_CHECK(ret);

    power_start();
    /* The USB cable link first: its UART buffers (8 KB + 4 KB) need one
     * large free block, which Wi-Fi and Bluetooth start-up break up. */
    serial_start();
    net_start();
    hfp_start();
    ota_start();
    ESP_LOGI(TRRN_TAG, "Trrn bridge %s running", TRRN_FW_VERSION);
}
