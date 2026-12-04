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
#include <stdlib.h>

#include "esp_bt.h"
#include "esp_bt_main.h"
#include "esp_bt_device.h"
#include "esp_gap_bt_api.h"
#include "esp_hf_client_api.h"
#include "esp_log.h"
#include "esp_system.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "sdkconfig.h"

#include "bridge.h"

static esp_bd_addr_t s_peer;
static bool s_peer_known;
static bool s_slc_connected;
static volatile TickType_t s_reconnect_at;
static int s_audio_rate; /* 0 when no audio link, else 8000 or 16000 */
static int s_call_setup; /* esp_hf_client_callsetup_t */
static int s_call_active;
static char s_number[32];

static void emit_call_event(void)
{
    bool in_call = s_call_setup != 0 || s_call_active != 0;
    power_set_call(in_call, s_audio_rate != 0);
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

bool hfp_call_audio_open(void)
{
    return s_audio_rate != 0;
}

bool hfp_connected(void)
{
    return s_slc_connected;
}

/* ---- audio from the app into the call (jitter buffer) ------------------
 *
 * The phone's SCO link is the clock: every frame the phone sends us lets us
 * send one frame back (credits). Audio from the app arrives over Wi-Fi in
 * bursts, so it waits in a jitter buffer that starts playing once it holds
 * the target delay; a missing frame is covered by repeating the last one,
 * fading, then silence. */

#define JB_BYTES 19200 /* 600 ms at 16 kHz */

static portMUX_TYPE s_jb_lock = portMUX_INITIALIZER_UNLOCKED;
static uint8_t *s_jb;
static size_t s_jb_head, s_jb_fill;
static bool s_jb_playing;
static int s_target_ms = 80;
static uint32_t s_credit;
static uint8_t s_last_out[240];
static size_t s_last_len;
static int s_conceal_run;

static struct {
    uint32_t sco_in, sco_out, out_real, out_conceal, out_silence, underruns, overflow_drop, credit_starved;
    int peak_in, peak_out;
} s_st;

static int bytes_per_ms(void)
{
    return (s_audio_rate ? s_audio_rate : 16000) / 1000 * 2;
}

static int peak_of(const uint8_t *buf, size_t len)
{
    int peak = 0;
    const int16_t *p = (const int16_t *)buf;
    for (size_t i = 0; i < len / 2; i++) {
        int v = p[i] < 0 ? -p[i] : p[i];
        if (v > peak) {
            peak = v;
        }
    }
    return peak;
}

static void audio_from_phone(const uint8_t *buf, uint32_t len)
{
    /* PCM 16-bit mono from the phone (decoded by the stack for mSBC). */
    s_st.sco_in++;
    int pk = peak_of(buf, len);
    if (pk > s_st.peak_in) {
        s_st.peak_in = pk;
    }
    net_send_audio(buf, len);
    /* One frame in lets one frame out: keeps our sending on the link's clock. */
    portENTER_CRITICAL(&s_jb_lock);
    s_credit += len;
    if (s_credit > 4 * len) {
        s_credit = 4 * len;
    }
    portEXIT_CRITICAL(&s_jb_lock);
    esp_hf_client_outgoing_data_ready();
}

static uint32_t audio_to_phone(uint8_t *buf, uint32_t len)
{
    if (!s_jb || len > sizeof(s_last_out)) {
        return 0;
    }
    bool real = false;
    portENTER_CRITICAL(&s_jb_lock);
    if (s_credit < len) {
        portEXIT_CRITICAL(&s_jb_lock);
        return 0; /* the stack stops asking until the next frame from the phone */
    }
    s_credit -= len;
    size_t target = (size_t)s_target_ms * bytes_per_ms();
    if (!s_jb_playing && s_jb_fill >= target) {
        s_jb_playing = true;
    }
    if (s_jb_playing && s_jb_fill >= len) {
        for (size_t i = 0; i < len; i++) {
            buf[i] = s_jb[(s_jb_head + i) % JB_BYTES];
        }
        s_jb_head = (s_jb_head + len) % JB_BYTES;
        s_jb_fill -= len;
        real = true;
        /* More delay than needed (after a burst): play slightly fast by
         * skipping one sample per frame until back near the target. */
        if (s_jb_fill > target + 60 * (size_t)bytes_per_ms() && s_jb_fill >= 2) {
            s_jb_head = (s_jb_head + 2) % JB_BYTES;
            s_jb_fill -= 2;
        }
    } else if (s_jb_playing) {
        /* Ran dry: wait for the target delay again before playing. */
        s_jb_playing = false;
        s_st.underruns++;
    }
    portEXIT_CRITICAL(&s_jb_lock);

    s_st.sco_out++;
    if (real) {
        s_st.out_real++;
        s_conceal_run = 0;
        memcpy(s_last_out, buf, len);
        s_last_len = len;
        int pk = peak_of(buf, len);
        if (pk > s_st.peak_out) {
            s_st.peak_out = pk;
        }
    } else if (s_last_len == len && s_conceal_run < 4) {
        /* Cover a short gap with the last frame, quieter each time. */
        s_conceal_run++;
        int16_t *d = (int16_t *)buf;
        const int16_t *src = (const int16_t *)s_last_out;
        int shift = s_conceal_run;
        for (size_t i = 0; i < len / 2; i++) {
            d[i] = src[i] >> shift;
        }
        s_st.out_conceal++;
    } else {
        memset(buf, 0, len);
        s_st.out_silence++;
    }
    return len;
}

/* Soft limiter: the iPhone's voice arrives close to full scale, which
 * clips in the call (buzzing). Above half scale, halve the excess. */
static void limit(uint8_t *pcm, size_t len)
{
    int16_t *s = (int16_t *)pcm;
    for (size_t i = 0; i < len / 2; i++) {
        int v = s[i];
        int a = v < 0 ? -v : v;
        if (a > 16384) {
            a = 16384 + (a - 16384) / 2;
            s[i] = (int16_t)(v < 0 ? -a : a);
        }
    }
}

void hfp_audio_from_peer(const uint8_t *pcm_in, size_t len)
{
    if (!s_jb || s_audio_rate == 0) {
        return;
    }
    uint8_t *pcm = (uint8_t *)pcm_in;
    limit(pcm, len);
    portENTER_CRITICAL(&s_jb_lock);
    /* Too much delay built up (a burst after a stall): drop just the oldest
     * excess, so a long gap costs a short cut instead of a big jump. */
    size_t limit = (size_t)(s_target_ms + 250) * bytes_per_ms();
    if (limit > JB_BYTES) {
        limit = JB_BYTES;
    }
    if (s_jb_fill + len > limit) {
        size_t drop = s_jb_fill + len - limit;
        if (drop > s_jb_fill) {
            drop = s_jb_fill;
        }
        drop &= ~(size_t)1;
        s_jb_head = (s_jb_head + drop) % JB_BYTES;
        s_jb_fill -= drop;
        s_st.overflow_drop++;
    }
    size_t tail = (s_jb_head + s_jb_fill) % JB_BYTES;
    for (size_t i = 0; i < len && s_jb_fill < JB_BYTES; i++) {
        s_jb[(tail + i) % JB_BYTES] = pcm[i];
        s_jb_fill++;
    }
    portEXIT_CRITICAL(&s_jb_lock);
}

/* Follows how bursty Wi-Fi is: the target delay covers the longest recent gap. */
static void adapt_target(int max_gap_ms)
{
    int t = max_gap_ms + 20;
    if (t < 60) {
        t = 60;
    }
    if (t > 320) {
        t = 320;
    }
    /* Grow at once, shrink slowly. */
    s_target_ms = t > s_target_ms ? t : (s_target_ms * 7 + t) / 8;
}

static void audio_open(int rate)
{
    s_audio_rate = rate;
    power_set_call(true, true);
    portENTER_CRITICAL(&s_jb_lock);
    s_jb_head = s_jb_fill = 0;
    s_jb_playing = false;
    s_credit = 0;
    portEXIT_CRITICAL(&s_jb_lock);
    if (!s_jb) {
        s_jb = malloc(JB_BYTES);
    }
    if (!s_jb) {
        ESP_LOGE(TRRN_TAG, "no memory for the jitter buffer: no audio into the call");
    }
    s_last_len = 0;
    memset(&s_st, 0, sizeof(s_st));
    net_reset_stats();
    esp_hf_client_register_data_callback(audio_from_phone, audio_to_phone);
    usb_call_audio(true);
    char json[64];
    snprintf(json, sizeof(json), "{\"t\":\"audio\",\"rate\":%d}", rate);
    net_send_event(json);
}

static void audio_close(void)
{
    s_audio_rate = 0;
    power_set_call(s_call_setup != 0 || s_call_active != 0, false);
    usb_call_audio(false);
    net_send_event("{\"t\":\"audio\",\"rate\":0}");
}

/* Every 2 s during a call: what went through each side, on the serial log
 * and to the app (event "stats"). */
static void stats_task(void *arg)
{
    while (true) {
        vTaskDelay(pdMS_TO_TICKS(2000));
        if (s_audio_rate == 0) {
            continue;
        }
        char net[200];
        int max_gap = net_stats_json(net, sizeof(net));
        adapt_target(max_gap);
        char json[480];
        snprintf(json, sizeof(json),
                 "{\"t\":\"stats\",\"rate\":%d,\"sco_in\":%" PRIu32 ",\"sco_out\":%" PRIu32 ",\"real\":%" PRIu32
                 ",\"conceal\":%" PRIu32 ",\"silence\":%" PRIu32 ",\"under\":%" PRIu32 ",\"drop\":%" PRIu32
                 ",\"jb_ms\":%d,\"target_ms\":%d,\"peak_in\":%d,\"peak_out\":%d,\"usb\":%d,\"usb_bad\":%" PRIu32 ",\"jb_ok\":%d,\"heap\":%u,%s}",
                 s_audio_rate, s_st.sco_in, s_st.sco_out, s_st.out_real, s_st.out_conceal, s_st.out_silence,
                 s_st.underruns, s_st.overflow_drop, (int)(s_jb_fill / bytes_per_ms()), s_target_ms, s_st.peak_in,
                 s_st.peak_out, usb_active(), usb_take_bad(), s_jb != NULL,
                 (unsigned)esp_get_free_heap_size(), net);
        ESP_LOGI(TRRN_TAG, "%s", json);
        net_send_event(json);
        memset(&s_st, 0, sizeof(s_st));
    }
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
    case ESP_HF_CLIENT_CONNECTION_STATE_EVT: {
        int st = param->conn_stat.state;
        ESP_LOGI(TRRN_TAG, "HFP connection state %d", st);
        memcpy(s_peer, param->conn_stat.remote_bda, ESP_BD_ADDR_LEN);
        s_peer_known = true;
        bool connected = st == ESP_HF_CLIENT_CONNECTION_STATE_SLC_CONNECTED;
        s_slc_connected = connected;
        if (connected) {
            /* Stop inquiry scans while connected so BT radio stays dedicated to the link. */
            esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_NON_DISCOVERABLE);
        } else if (st == ESP_HF_CLIENT_CONNECTION_STATE_DISCONNECTED) {
            esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_GENERAL_DISCOVERABLE);
            s_reconnect_at = xTaskGetTickCount() + pdMS_TO_TICKS(2000);
        }
        char json[96];
        snprintf(json, sizeof(json), "{\"t\":\"phone\",\"state\":\"%s\",\"hfp_state\":%d}",
                 connected ? "connected" : "disconnected", st);
        net_send_event(json);
        break;
    }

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
 * it restarts or drops, so ask the last paired phone soon while disconnected. */
static void reconnect_task(void *arg)
{
    TickType_t last_try = 0;
    while (true) {
        vTaskDelay(pdMS_TO_TICKS(s_slc_connected ? 5000 : 2000));
        TickType_t now = xTaskGetTickCount();
        if (!s_slc_connected && esp_bt_gap_get_bond_device_num() > 0 &&
            now >= s_reconnect_at && now - last_try >= pdMS_TO_TICKS(5000)) {
            last_try = now;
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

    /* The jitter buffer is needed for every call: take it now, while the
     * heap is still free (1.9.0 allocated it at call time and, with larger
     * serial buffers, got nothing: the far end heard silence). */
    s_jb = malloc(JB_BYTES);
    ESP_ERROR_CHECK(esp_hf_client_register_callback(hf_client_cb));
    ESP_ERROR_CHECK(esp_hf_client_init());
    spp_start();
    esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_GENERAL_DISCOVERABLE);

    ESP_LOGI(TRRN_TAG, "Bluetooth ready as \"%s\"", CONFIG_TRRN_BT_NAME);
    reconnect_last_phone();
    xTaskCreatePinnedToCore(reconnect_task, "trrn_reconnect", 3072, NULL, 2, NULL, 0);
    xTaskCreatePinnedToCore(stats_task, "trrn_stats", 4096, NULL, 2, NULL, 1);
}
