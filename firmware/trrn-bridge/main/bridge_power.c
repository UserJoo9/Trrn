/*
 * Trrn bridge: power. There is no power saving: the CPU stays at full speed,
 * there is no light sleep and Wi-Fi power save is off (WIFI_PS_NONE), always.
 * Eco mode (1.9.4) is gone: the "ECO:" command is accepted and ignored, and
 * an "eco" value saved in NVS by 1.9.4 is not read.
 *
 * Kept from it, for the radio and not for power: on the USB cable Wi-Fi is
 * not needed, so it stays stopped (unless a scan or an update needs it).
 * With Wi-Fi up on the cable (1.9.5) Wi-Fi and Bluetooth share the radio,
 * and the SIM phone's codec negotiation at the start of a call timed out.
 *
 * power_set_* run from the Bluetooth task: they never call into Wi-Fi.
 */
#include "esp_log.h"
#include "esp_wifi.h"

#include "bridge.h"

static volatile bool s_in_call;
static volatile bool s_audio_open;
static volatile bool s_usb_on;
static volatile bool s_ota_on;
static volatile bool s_scan_on;

void power_sync(void)
{
    if (!usb_wifi_stopped()) {
        esp_wifi_set_ps(WIFI_PS_NONE);
    }
}

void power_start(void)
{
    ESP_LOGI(TRRN_TAG, "power: full speed, no sleep, Wi-Fi power save off");
}

void power_set_eco(bool on)
{
    (void)on;
}

bool power_eco(void)
{
    return false;
}

bool power_in_call(void)
{
    return s_in_call || s_audio_open;
}

void power_set_call(bool active, bool audio_open)
{
    s_in_call = active;
    s_audio_open = audio_open;
}

void power_set_usb(bool active)
{
    s_usb_on = active;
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
    return s_usb_on;
}
