#include "gatt_svc.h"
#include "proto_const.h"
#include "spp_frag.h"

#include <assert.h>
#include <inttypes.h>
#include <string.h>

#include "esp_log.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "host/ble_att.h"
#include "host/ble_hs.h"
#include "host/ble_hs_mbuf.h"
#include "host/ble_uuid.h"
#include "host/util/util.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"

static const char *TAG = "metrix_gatt";

/* Implemented in proto_sm.c and esp_ota_stub.c */
extern void proto_sm_on_abf1(const uint8_t *data, size_t len);
extern void proto_sm_on_abf3(const uint8_t *data, size_t len);
extern void esp_ota_stub_on_abf5(const uint8_t *data, size_t len);
extern void esp_ota_stub_on_abf6(const uint8_t *data, size_t len);

static uint16_t s_conn_handle = BLE_HS_CONN_HANDLE_NONE;
static uint8_t s_own_addr_type = 0;
static uint16_t s_abf1_val_handle = 0;
static uint16_t s_abf2_val_handle = 0;
static uint16_t s_abf3_val_handle = 0;
static uint16_t s_abf4_val_handle = 0;
static uint16_t s_abf5_val_handle = 0;
static uint16_t s_abf6_val_handle = 0;

static const ble_uuid16_t s_svc_abf0_uuid = BLE_UUID16_INIT(METRIX_SVC_UUID16);
static const ble_uuid16_t s_chr_abf1_uuid = BLE_UUID16_INIT(METRIX_CHR_ABF1_UUID16);
static const ble_uuid16_t s_chr_abf2_uuid = BLE_UUID16_INIT(METRIX_CHR_ABF2_UUID16);
static const ble_uuid16_t s_chr_abf3_uuid = BLE_UUID16_INIT(METRIX_CHR_ABF3_UUID16);
static const ble_uuid16_t s_chr_abf4_uuid = BLE_UUID16_INIT(METRIX_CHR_ABF4_UUID16);
static const ble_uuid128_t s_chr_abf5_uuid = BLE_UUID128_INIT(METRIX_CHR_ABF5_UUID128_BYTES);
static const ble_uuid128_t s_chr_abf6_uuid = BLE_UUID128_INIT(METRIX_CHR_ABF6_UUID128_BYTES);

static void gatt_advertise(void);
static int gatt_gap_event(struct ble_gap_event *event, void *arg);

static int gatt_chr_access(uint16_t conn_handle, uint16_t attr_handle,
                           struct ble_gatt_access_ctxt *ctxt, void *arg) {
    (void)conn_handle;
    (void)arg;

    if (ctxt->op == BLE_GATT_ACCESS_OP_READ_CHR) {
        const uint8_t zero = 0x00;
        int rc = os_mbuf_append(ctxt->om, &zero, sizeof(zero));
        return rc == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
    }

    if (ctxt->op == BLE_GATT_ACCESS_OP_WRITE_CHR) {
        static uint8_t rx_buf[512];
        uint16_t pkt_len = OS_MBUF_PKTLEN(ctxt->om);
        if (pkt_len > sizeof(rx_buf)) {
            ESP_LOGW(TAG, "Write exceeds 512 B buffer (%u)", pkt_len);
            return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
        }
        uint16_t flat_len = 0;
        int rc = ble_hs_mbuf_to_flat(ctxt->om, rx_buf, sizeof(rx_buf), &flat_len);
        if (rc != 0) {
            return BLE_ATT_ERR_UNLIKELY;
        }

        if (attr_handle == s_abf1_val_handle) {
            proto_sm_on_abf1(rx_buf, flat_len);
        } else if (attr_handle == s_abf3_val_handle) {
            proto_sm_on_abf3(rx_buf, flat_len);
        } else if (attr_handle == s_abf5_val_handle) {
            esp_ota_stub_on_abf5(rx_buf, flat_len);
        } else if (attr_handle == s_abf6_val_handle) {
            esp_ota_stub_on_abf6(rx_buf, flat_len);
        } else {
            return BLE_ATT_ERR_UNLIKELY;
        }
        return 0;
    }

    return BLE_ATT_ERR_UNLIKELY;
}

static const struct ble_gatt_svc_def s_gatt_svcs[] = {
    {
        .type = BLE_GATT_SVC_TYPE_PRIMARY,
        .uuid = &s_svc_abf0_uuid.u,
        .characteristics = (struct ble_gatt_chr_def[]) {
            {
                /* ABF1: SPP in -> STM32 (read + write-without-response only) */
                .uuid = &s_chr_abf1_uuid.u,
                .access_cb = gatt_chr_access,
                .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_WRITE_NO_RSP,
                .val_handle = &s_abf1_val_handle,
            },
            {
                /* ABF2: SPP out <- STM32 (read + notify) */
                .uuid = &s_chr_abf2_uuid.u,
                .access_cb = gatt_chr_access,
                .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY,
                .val_handle = &s_abf2_val_handle,
            },
            {
                /* ABF3: command BLE01* (read + write-without-response) */
                .uuid = &s_chr_abf3_uuid.u,
                .access_cb = gatt_chr_access,
                .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_WRITE_NO_RSP,
                .val_handle = &s_abf3_val_handle,
            },
            {
                /* ABF4: unused notify characteristic (matches real GATT table) */
                .uuid = &s_chr_abf4_uuid.u,
                .access_cb = gatt_chr_access,
                .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY,
                .val_handle = &s_abf4_val_handle,
            },
            {
                /* ABF5: ESP32 OTA control (non-base 128-bit UUID, read + write-no-rsp) */
                .uuid = &s_chr_abf5_uuid.u,
                .access_cb = gatt_chr_access,
                .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_WRITE_NO_RSP,
                .val_handle = &s_abf5_val_handle,
            },
            {
                /* ABF6: ESP32 OTA data (non-base 128-bit UUID, read + write-no-rsp) */
                .uuid = &s_chr_abf6_uuid.u,
                .access_cb = gatt_chr_access,
                .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_WRITE_NO_RSP,
                .val_handle = &s_abf6_val_handle,
            },
            { 0 }
        },
    },
    { 0 }
};

uint16_t gatt_current_mtu(void) {
    if (s_conn_handle == BLE_HS_CONN_HANDLE_NONE) {
        return 23;
    }
    uint16_t mtu = ble_att_mtu(s_conn_handle);
    return mtu < 23 ? 23 : mtu;
}

static void emit_abf2_pkt(const uint8_t *pkt, size_t len, void *ctx) {
    (void)ctx;
    struct os_mbuf *om = ble_hs_mbuf_from_flat(pkt, (uint16_t)len);
    if (!om) {
        ESP_LOGE(TAG, "Failed to allocate mbuf for ABF2 notify (%u B)", (unsigned)len);
        return;
    }
    int rc = ble_gatts_notify_custom(s_conn_handle, s_abf2_val_handle, om);
    if (rc != 0) {
        ESP_LOGW(TAG, "ble_gatts_notify_custom rc=%d", rc);
    }
    vTaskDelay(pdMS_TO_TICKS(2));
}

int gatt_notify_abf2(const uint8_t *data, size_t len) {
    if (s_conn_handle == BLE_HS_CONN_HANDLE_NONE) {
        ESP_LOGW(TAG, "Cannot notify ABF2 while disconnected");
        return -1;
    }
    if (len == 0) {
        return 0;
    }
    uint16_t mtu = gatt_current_mtu();
    int n = spp_fragment_encode(data, len, mtu, emit_abf2_pkt, NULL);
    return n < 0 ? -1 : 0;
}

int gatt_notify_abf2_str(const char *msg) {
    return gatt_notify_abf2((const uint8_t *)msg, strlen(msg));
}

static void gatt_advertise(void) {
    struct ble_hs_adv_fields fields;
    memset(&fields, 0, sizeof(fields));
    fields.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;
    fields.tx_pwr_lvl_is_present = 1;
    fields.tx_pwr_lvl = BLE_HS_ADV_TX_PWR_LVL_AUTO;
    fields.uuids16 = (ble_uuid16_t[]){ BLE_UUID16_INIT(METRIX_SVC_UUID16) };
    fields.num_uuids16 = 1;
    fields.uuids16_is_complete = 1;

    int rc = ble_gap_adv_set_fields(&fields);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_gap_adv_set_fields failed rc=%d", rc);
        return;
    }

    static const uint8_t s_mfg_data[3] = { 0x41, 0x4D, 0x53 }; /* "AMS" */
    struct ble_hs_adv_fields rsp_fields;
    memset(&rsp_fields, 0, sizeof(rsp_fields));
    const char *name = ble_svc_gap_device_name();
    rsp_fields.name = (const uint8_t *)name;
    rsp_fields.name_len = strlen(name);
    rsp_fields.name_is_complete = 1;
    rsp_fields.mfg_data = s_mfg_data;
    rsp_fields.mfg_data_len = sizeof(s_mfg_data);

    rc = ble_gap_adv_rsp_set_fields(&rsp_fields);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_gap_adv_rsp_set_fields failed rc=%d", rc);
        return;
    }

    struct ble_gap_adv_params adv_params;
    memset(&adv_params, 0, sizeof(adv_params));
    adv_params.conn_mode = BLE_GAP_CONN_MODE_UND;
    adv_params.disc_mode = BLE_GAP_DISC_MODE_GEN;
    rc = ble_gap_adv_start(s_own_addr_type, NULL, BLE_HS_FOREVER,
                           &adv_params, gatt_gap_event, NULL);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_gap_adv_start failed rc=%d", rc);
    }
}

static int gatt_gap_event(struct ble_gap_event *event, void *arg) {
    (void)arg;
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (event->connect.status == 0) {
            s_conn_handle = event->connect.conn_handle;
            ESP_LOGI(TAG, "Connected handle=%u mtu=%u; initiating security",
                     s_conn_handle, gatt_current_mtu());
            int sec_rc = ble_gap_security_initiate(s_conn_handle);
            if (sec_rc != 0) {
                ESP_LOGW(TAG, "ble_gap_security_initiate rc=%d", sec_rc);
            }
        } else {
            s_conn_handle = BLE_HS_CONN_HANDLE_NONE;
            gatt_advertise();
        }
        return 0;

    case BLE_GAP_EVENT_ENC_CHANGE: {
        struct ble_gap_conn_desc desc;
        if (ble_gap_conn_find(event->enc_change.conn_handle, &desc) == 0) {
            ESP_LOGI(TAG, "ENC_CHANGE status=%d encrypted=%d authenticated=%d bonded=%d",
                     event->enc_change.status, desc.sec_state.encrypted,
                     desc.sec_state.authenticated, desc.sec_state.bonded);
        }
        return 0;
    }

    case BLE_GAP_EVENT_REPEAT_PAIRING: {
        struct ble_gap_conn_desc desc;
        int rc = ble_gap_conn_find(event->repeat_pairing.conn_handle, &desc);
        if (rc == 0) {
            ble_store_util_delete_peer(&desc.peer_id_addr);
        }
        return BLE_GAP_REPEAT_PAIRING_RETRY;
    }

    case BLE_GAP_EVENT_PASSKEY_ACTION: {
        struct ble_sm_io pkey;
        memset(&pkey, 0, sizeof(pkey));
        if (event->passkey.params.action == BLE_SM_IOACT_DISP) {
            pkey.action = BLE_SM_IOACT_DISP;
            pkey.passkey = METRIX_STATIC_PASSKEY;
            ESP_LOGI(TAG, "PASSKEY_ACTION DISP static passkey=%" PRIu32, pkey.passkey);
            int rc = ble_sm_inject_io(event->passkey.conn_handle, &pkey);
            ESP_LOGI(TAG, "ble_sm_inject_io rc=%d", rc);
        }
        return 0;
    }

    case BLE_GAP_EVENT_DISCONNECT:
        ESP_LOGI(TAG, "Disconnected reason=%d", event->disconnect.reason);
        s_conn_handle = BLE_HS_CONN_HANDLE_NONE;
        gatt_advertise();
        return 0;

    case BLE_GAP_EVENT_MTU:
        ESP_LOGI(TAG, "MTU updated conn=%u mtu=%u",
                 event->mtu.conn_handle, event->mtu.value);
        return 0;

    case BLE_GAP_EVENT_ADV_COMPLETE:
        gatt_advertise();
        return 0;

    default:
        return 0;
    }
}

static void gatt_on_reset(int reason) {
    ESP_LOGW(TAG, "NimBLE host reset reason=%d", reason);
}

static void gatt_on_sync(void) {
    int rc = ble_hs_util_ensure_addr(0);
    assert(rc == 0);
    rc = ble_hs_id_infer_auto(0, &s_own_addr_type);
    assert(rc == 0);
    gatt_advertise();
}

static void gatt_host_task(void *param) {
    (void)param;
    nimble_port_run();
    nimble_port_freertos_deinit();
}

int gatt_svc_init(void) {
    ble_svc_gap_init();
    ble_svc_gatt_init();

    int rc = ble_gatts_count_cfg(s_gatt_svcs);
    if (rc != 0) {
        return rc;
    }
    rc = ble_gatts_add_svcs(s_gatt_svcs);
    if (rc != 0) {
        return rc;
    }
    return ble_svc_gap_device_name_set(METRIX_DEVICE_NAME);
}

void ble_store_config_init(void);

void gatt_svc_start(void) {
    ble_hs_cfg.reset_cb = gatt_on_reset;
    ble_hs_cfg.sync_cb = gatt_on_sync;
    ble_hs_cfg.store_status_cb = ble_store_util_status_rr;

    /* AUTHEN SC+MITM+BOND (0x0D), IOCAP DisplayOnly (0x00), static passkey */
    ble_hs_cfg.sm_bonding = 1;
    ble_hs_cfg.sm_mitm = 1;
    ble_hs_cfg.sm_sc = 1;
    ble_hs_cfg.sm_io_cap = BLE_HS_IO_DISPLAY_ONLY;
    ble_hs_cfg.sm_our_key_dist |= BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
    ble_hs_cfg.sm_their_key_dist |= BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;

    ble_store_config_init();
    nimble_port_freertos_init(gatt_host_task);
}
