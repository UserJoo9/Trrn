/*
 * Trrn bridge: Bluetooth side.
 *
 * The ESP32 pairs with the SIM phone as a hands-free device (like a car kit),
 * so the phone sends call audio and call events here over HFP. Audio is
 * routed through the CPU (HCI data path) and forwarded to the app over UDP.
 */
#include <stdio.h>
#include <string.h>
#include <inttypes.h>

#include "esp_bt.h"
#include "esp_bt_main.h"
#include "esp_bt_device.h"
#include "esp_gap_bt_api.h"
#include "esp_hf_client_api.h"
#include "esp_log.h"
#include "freertos/FreeRTOS.h"
#include "freertos/ringbuf.h"
#include "freertos/task.h"
#include "sdkconfig.h"

#include "bridge.h"

/* About 150 ms of 16 kHz audio from the app waiting to go to the phone. */
#define TX_RINGBUF_SIZE 4800

static esp_bd_addr_t s_peer;
static bool s_peer_known;
static bool s_slc_connected;
static int s_audio_rate; /* 0 when no audio link, else 8000 or 16000 */
static int s_call_setup; /* esp_hf_client_callsetup_t */
static int s_call_active;
static char s_number[32];
static RingbufHandle_t s_tx_rb;

static void emit_call_event(void)
{
    const char *state = "idle";
    if (s_call_setup == ESP_HF_CALL_SETUP_STATUS_INCOMING) {
        state = "ringing";
    } else if (s_call_setup == ESP_HF_CALL_SETUP_STATUS_OUTGOING_DIALING ||
               s_call_setup == ESP_HF_CALL_SETUP_STATUS_OUTGOING_ALERTING) {
        state = "dialing";
    } else if (s_call_active) {
        state = "active";
    }
    char json[128];
    snprintf(json, sizeof(json), "{\"t\":\"call\",\"state\":\"%s\",\"number\":\"%s\"}", state, s_number);
    net_send_event(json);
    if (strcmp(state, "idle") == 0) {
        s_number[0] = '\0';
    }
}

void hfp_describe_state(char *out, size_t size)
{
    snprintf(out, size,
             "\"bt\":\"%s\",\"audio_rate\":%d,\"call_active\":%d,\"call_setup\":%d",
             s_slc_connected ? "connected" : (s_peer_known ? "known" : "unpaired"),
             s_audio_rate, s_call_active, s_call_setup);
}

bool hfp_connected(void)
{
    return s_slc_connected;
}

/* ---- audio over HCI ---------------------------------------------------- */

static void audio_from_phone(const uint8_t *buf, uint32_t len)
{
    /* PCM 16-bit mono from the phone (decoded by the stack for mSBC). */
    net_send_audio(buf, len);
}

static uint32_t audio_to_phone(uint8_t *buf, uint32_t len)
{
    if (!s_tx_rb) {
        return 0;
    }
    size_t got = 0;
    uint8_t *data = xRingbufferReceiveUpTo(s_tx_rb, &got, 0, len);
    if (!data) {
        /* Nothing from the app yet: send silence so the link keeps its timing. */
        memset(buf, 0, len);
        return len;
    }
    memcpy(buf, data, got);
    vRingbufferReturnItem(s_tx_rb, data);
    if (got < len) {
        /* The ring buffer wrapped: fetch the rest, or pad with silence. */
        size_t more = 0;
        uint8_t *rest = xRingbufferReceiveUpTo(s_tx_rb, &more, 0, len - got);
        if (rest) {
            memcpy(buf + got, rest, more);
            vRingbufferReturnItem(s_tx_rb, rest);
            got += more;
        }
        memset(buf + got, 0, len - got);
    }
    return len;
}

void hfp_audio_from_peer(const uint8_t *pcm, size_t len)
{
    if (!s_tx_rb || s_audio_rate == 0) {
        return;
    }
    /* Drop audio instead of blocking when the app sends faster than the link. */
    if (xRingbufferSend(s_tx_rb, pcm, len, 0) == pdTRUE) {
        esp_hf_client_outgoing_data_ready();
    }
}

static void audio_open(int rate)
{
    s_audio_rate = rate;
    if (!s_tx_rb) {
        s_tx_rb = xRingbufferCreate(TX_RINGBUF_SIZE, RINGBUF_TYPE_BYTEBUF);
    }
    esp_hf_client_register_data_callback(audio_from_phone, audio_to_phone);
    char json[64];
    snprintf(json, sizeof(json), "{\"t\":\"audio\",\"rate\":%d}", rate);
    net_send_event(json);
}

static void audio_close(void)
{
    s_audio_rate = 0;
    if (s_tx_rb) {
        vRingbufferDelete(s_tx_rb);
        s_tx_rb = NULL;
    }
    net_send_event("{\"t\":\"audio\",\"rate\":0}");
}

/* ---- commands from the app ---------------------------------------------- */

void hfp_answer(void)
{
    esp_hf_client_answer_call();
}

void hfp_hang_up(void)
{
    esp_hf_client_reject_call(); /* AT+CHUP: rejects a ringing call or ends an active one */
}

void hfp_dial(const char *number)
{
    if (number && number[0]) {
        esp_hf_client_dial(number);
    }
}

/* ---- HFP events ---------------------------------------------------------- */

static void hf_client_cb(esp_hf_client_cb_event_t event, esp_hf_client_cb_param_t *param)
{
    switch (event) {
    case ESP_HF_CLIENT_CONNECTION_STATE_EVT:
        ESP_LOGI(TRRN_TAG, "HFP connection state %d", param->conn_stat.state);
        memcpy(s_peer, param->conn_stat.remote_bda, ESP_BD_ADDR_LEN);
        s_peer_known = true;
        s_slc_connected = param->conn_stat.state == ESP_HF_CLIENT_CONNECTION_STATE_SLC_CONNECTED;
        net_send_event(s_slc_connected ? "{\"t\":\"phone\",\"state\":\"connected\"}"
                                       : "{\"t\":\"phone\",\"state\":\"disconnected\"}");
        break;

    case ESP_HF_CLIENT_AUDIO_STATE_EVT:
        ESP_LOGI(TRRN_TAG, "HFP audio state %d", param->audio_stat.state);
        if (param->audio_stat.state == ESP_HF_CLIENT_AUDIO_STATE_CONNECTED) {
            audio_open(8000);
        } else if (param->audio_stat.state == ESP_HF_CLIENT_AUDIO_STATE_CONNECTED_MSBC) {
            audio_open(16000);
        } else if (param->audio_stat.state == ESP_HF_CLIENT_AUDIO_STATE_DISCONNECTED) {
            audio_close();
        }
        break;

    case ESP_HF_CLIENT_CIND_CALL_EVT:
        s_call_active = param->call.status;
        emit_call_event();
        break;

    case ESP_HF_CLIENT_CIND_CALL_SETUP_EVT:
        s_call_setup = param->call_setup.status;
        emit_call_event();
        break;

    case ESP_HF_CLIENT_CLIP_EVT:
        /* Caller ID, sent while the phone rings. */
        if (param->clip.number) {
            strlcpy(s_number, param->clip.number, sizeof(s_number));
            emit_call_event();
        }
        break;

    case ESP_HF_CLIENT_RING_IND_EVT:
        net_send_event("{\"t\":\"ring\"}");
        break;

    case ESP_HF_CLIENT_CIND_BATTERY_LEVEL_EVT: {
        char json[48];
        snprintf(json, sizeof(json), "{\"t\":\"phone_battery\",\"level\":%d}", param->battery_level.value);
        net_send_event(json);
        break;
    }

    case ESP_HF_CLIENT_CIND_SIGNAL_STRENGTH_EVT: {
        char json[48];
        snprintf(json, sizeof(json), "{\"t\":\"signal\",\"level\":%d}", param->signal_strength.value);
        net_send_event(json);
        break;
    }

    default:
        break;
    }
}

/* ---- pairing ------------------------------------------------------------- */

static void gap_cb(esp_bt_gap_cb_event_t event, esp_bt_gap_cb_param_t *param)
{
    switch (event) {
    case ESP_BT_GAP_AUTH_CMPL_EVT:
        if (param->auth_cmpl.stat == ESP_BT_STATUS_SUCCESS) {
            ESP_LOGI(TRRN_TAG, "paired with %s", param->auth_cmpl.device_name);
        } else {
            ESP_LOGE(TRRN_TAG, "pairing failed: %d", param->auth_cmpl.stat);
        }
        break;
    case ESP_BT_GAP_CFM_REQ_EVT:
        /* Accept the numeric comparison shown on the phone. */
        ESP_LOGI(TRRN_TAG, "pairing code %06" PRIu32, param->cfm_req.num_val);
        esp_bt_gap_ssp_confirm_reply(param->cfm_req.bda, true);
        break;
    case ESP_BT_GAP_PIN_REQ_EVT: {
        esp_bt_pin_code_t pin = {'0', '0', '0', '0'};
        esp_bt_gap_pin_reply(param->pin_req.bda, true, 4, pin);
        break;
    }
    default:
        break;
    }
}

static void reconnect_last_phone(void)
{
    int count = esp_bt_gap_get_bond_device_num();
    if (count <= 0) {
        ESP_LOGI(TRRN_TAG, "no paired phone yet: pair from the phone's Bluetooth settings");
        return;
    }
    esp_bd_addr_t list[4];
    if (count > 4) {
        count = 4;
    }
    if (esp_bt_gap_get_bond_device_list(&count, list) == ESP_OK && count > 0) {
        memcpy(s_peer, list[0], ESP_BD_ADDR_LEN);
        s_peer_known = true;
        esp_hf_client_connect(s_peer);
    }
}

/* Phones do not always reconnect to a hands-free device by themselves after
 * it restarts, so keep asking the last paired phone while disconnected. */
static void reconnect_task(void *arg)
{
    while (true) {
        vTaskDelay(pdMS_TO_TICKS(15000));
        if (!s_slc_connected && esp_bt_gap_get_bond_device_num() > 0) {
            ESP_LOGI(TRRN_TAG, "reconnecting to the paired phone");
            reconnect_last_phone();
        }
    }
}

void hfp_start(void)
{
    ESP_ERROR_CHECK(esp_bt_controller_mem_release(ESP_BT_MODE_BLE));
    esp_bt_controller_config_t bt_cfg = BT_CONTROLLER_INIT_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_bt_controller_init(&bt_cfg));
    ESP_ERROR_CHECK(esp_bt_controller_enable(ESP_BT_MODE_CLASSIC_BT));
    esp_bluedroid_config_t bd_cfg = BT_BLUEDROID_INIT_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_bluedroid_init_with_cfg(&bd_cfg));
    ESP_ERROR_CHECK(esp_bluedroid_enable());

    esp_bt_gap_set_device_name(CONFIG_TRRN_BT_NAME);
    esp_bt_gap_register_callback(gap_cb);
    esp_bt_sp_param_t param = ESP_BT_SP_IOCAP_MODE;
    esp_bt_io_cap_t iocap = ESP_BT_IO_CAP_NONE; /* "just works" pairing */
    esp_bt_gap_set_security_param(param, &iocap, sizeof(iocap));

    /* Show up as a hands-free audio device (car kit) in the phone's list. */
    esp_bt_cod_t cod = {
        .major = ESP_BT_COD_MAJOR_DEV_AV,
        .minor = 0x02, /* hands-free device */
        .service = ESP_BT_COD_SRVC_AUDIO | ESP_BT_COD_SRVC_TELEPHONY,
    };
    esp_bt_gap_set_cod(cod, ESP_BT_SET_COD_ALL);

    ESP_ERROR_CHECK(esp_hf_client_register_callback(hf_client_cb));
    ESP_ERROR_CHECK(esp_hf_client_init());
    esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_GENERAL_DISCOVERABLE);

    ESP_LOGI(TRRN_TAG, "Bluetooth ready as \"%s\"", CONFIG_TRRN_BT_NAME);
    reconnect_last_phone();
    xTaskCreatePinnedToCore(reconnect_task, "trrn_reconnect", 3072, NULL, 2, NULL, 0);
}
