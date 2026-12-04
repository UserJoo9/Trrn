/*
 * Trrn bridge: power management (Eco mode).
 *
 * When Eco mode is enabled (default), idle power is minimized by scaling the
 * CPU down (160 -> 40 MHz), allowing tickless light sleep when peripherals permit,
 * using Wi-Fi max modem sleep while idle on Wi-Fi, or turning Wi-Fi completely
 * off while idle on an active USB OTG cable.
 *
 * The instant a call begins ringing/dialing (before the first audio frame) or
 * during OTA, full CPU performance and WIFI_PS_NONE are restored so call audio
 * quality and latency remain completely untouched.
 */
#include "esp_log.h"
#include "esp_pm.h"
#include "esp_wifi.h"
#include "nvs.h"

#include "bridge.h"

static bool s_eco = true;
static volatile bool s_in_call;
static volatile bool s_audio_open;
static volatile bool s_usb_on;
static volatile bool s_ota_on;
static volatile bool s_scan_on;

static esp_pm_lock_handle_t s_cpu_lock;
static esp_pm_lock_handle_t s_ls_lock;
static esp_pm_lock_handle_t s_usb_apb_lock;
static esp_pm_lock_handle_t s_usb_ls_lock;
static bool s_perf_held;
static bool s_usb_held;

static void hold_perf(bool on)
{
    if (on == s_perf_held) {
        return;
    }
    s_perf_held = on;
    if (on) {
        if (s_cpu_lock) {
            esp_pm_lock_acquire(s_cpu_lock);
        }
        if (s_ls_lock) {
            esp_pm_lock_acquire(s_ls_lock);
        }
    } else {
        if (s_ls_lock) {
            esp_pm_lock_release(s_ls_lock);
        }
        if (s_cpu_lock) {
            esp_pm_lock_release(s_cpu_lock);
        }
    }
}

static void hold_usb(bool on)
{
    if (on == s_usb_held) {
        return;
    }
    s_usb_held = on;
    if (on) {
        if (s_usb_apb_lock) {
            esp_pm_lock_acquire(s_usb_apb_lock);
        }
        if (s_usb_ls_lock) {
            esp_pm_lock_acquire(s_usb_ls_lock);
        }
    } else {
        if (s_usb_ls_lock) {
            esp_pm_lock_release(s_usb_ls_lock);
        }
        if (s_usb_apb_lock) {
            esp_pm_lock_release(s_usb_apb_lock);
        }
    }
}

void power_sync(void)
{
    bool need_perf = !s_eco || s_in_call || s_audio_open || s_ota_on || s_scan_on;
    hold_perf(need_perf);
    hold_usb(s_usb_on);

    if (!usb_wifi_stopped()) {
        wifi_ps_type_t want_ps = need_perf ? WIFI_PS_NONE : WIFI_PS_MAX_MODEM;
        esp_wifi_set_ps(want_ps);
    }
}

void power_start(void)
{
    nvs_handle_t h;
    uint8_t v = 1;
    if (nvs_open("trrn", NVS_READONLY, &h) == ESP_OK) {
        nvs_get_u8(h, "eco", &v);
        nvs_close(h);
    }
    s_eco = v != 0;

    esp_pm_config_t pm = {
        .max_freq_mhz = 160,
        .min_freq_mhz = 40,
        .light_sleep_enable = true,
    };
    esp_err_t err = esp_pm_configure(&pm);
    if (err != ESP_OK) {
        ESP_LOGW(TRRN_TAG, "esp_pm_configure failed (%s), retrying without light sleep", esp_err_to_name(err));
        pm.light_sleep_enable = false;
        err = esp_pm_configure(&pm);
    }
    ESP_LOGI(TRRN_TAG, "power_start eco=%d pm=%s", s_eco, esp_err_to_name(err));

    esp_pm_lock_create(ESP_PM_CPU_FREQ_MAX, 0, "trrn_cpu", &s_cpu_lock);
    esp_pm_lock_create(ESP_PM_NO_LIGHT_SLEEP, 0, "trrn_ls", &s_ls_lock);
    esp_pm_lock_create(ESP_PM_APB_FREQ_MAX, 0, "trrn_usb_apb", &s_usb_apb_lock);
    esp_pm_lock_create(ESP_PM_NO_LIGHT_SLEEP, 0, "trrn_usb_ls", &s_usb_ls_lock);
    hold_perf(!s_eco);
}

void power_set_eco(bool on)
{
    s_eco = on;
    nvs_handle_t h;
    if (nvs_open("trrn", NVS_READWRITE, &h) == ESP_OK) {
        nvs_set_u8(h, "eco", on ? 1 : 0);
        nvs_commit(h);
        nvs_close(h);
    }
    ESP_LOGI(TRRN_TAG, "eco -> %d", on);
    power_sync();
}

bool power_eco(void)
{
    return s_eco;
}

bool power_in_call(void)
{
    return s_in_call || s_audio_open;
}

void power_set_call(bool active, bool audio_open)
{
    s_in_call = active;
    s_audio_open = audio_open;
    power_sync();
}

void power_set_usb(bool active)
{
    s_usb_on = active;
    power_sync();
}

void power_set_ota(bool active)
{
    s_ota_on = active;
    power_sync();
}

void power_set_scan(bool active)
{
    s_scan_on = active;
    power_sync();
}

bool power_want_wifi_off(void)
{
    if (s_scan_on || s_ota_on) {
        return false;
    }
    return s_usb_on && (s_audio_open || s_eco);
}
