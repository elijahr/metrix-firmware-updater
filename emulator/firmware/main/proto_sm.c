#include "proto_sm.h"
#include "gatt_svc.h"
#include "proto_const.h"

#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#include "esp_log.h"

static const char *TAG = "metrix_sm";

typedef enum {
    SM_IDLE = 0,
} sm_state_t;

static struct {
    bool locked;
    bool applied;
    sm_state_t state;
    char cmd_buf[16];
    size_t cmd_len;
} s_sm;

static void set_state(sm_state_t next) {
    if (s_sm.state != next) {
        ESP_LOGI(TAG, "State transition: %d -> %d", (int)s_sm.state, (int)next);
        s_sm.state = next;
    }
}

void proto_sm_init(void) {
    memset(&s_sm, 0, sizeof(s_sm));
    s_sm.locked = true;
    s_sm.state = SM_IDLE;
    ESP_LOGI(TAG, "Protocol SM initialized (locked=1, state=IDLE)");
}

static void dispatch_cmd(const char *cmd) {
    ESP_LOGI(TAG, "ABF1 command: %s* (locked=%d)", cmd, (int)s_sm.locked);

    if (strcmp(cmd, CMD_UNLOCK) == 0) {
        s_sm.locked = false;
        gatt_notify_abf2_str(MSG_UNLOCKED "*");
    } else if (strcmp(cmd, CMD_LOCK) == 0) {
        s_sm.locked = true;
        gatt_notify_abf2_str(MSG_LOCKED "*");
    } else if (strcmp(cmd, CMD_APP_VERSION) == 0) {
        char json[96];
        const char *ver = s_sm.applied ? MSG_NEW_MCU_VERSION : MSG_OLD_MCU_VERSION;
        snprintf(json, sizeof(json), "{\"mcu_firmware_version\":\"%s\"}*", ver);
        gatt_notify_abf2_str(json);
    } else if (strcmp(cmd, CMD_FIRMWARE) == 0 ||
               strcmp(cmd, CMD_ASSAY) == 0 ||
               strcmp(cmd, CMD_CHIP) == 0) {
        if (s_sm.locked) {
            ESP_LOGW(TAG, "Rejected %s while reader is locked", cmd);
            gatt_notify_abf2_str(MSG_READER_IS_LOCKED "*");
            return;
        }
        gatt_notify_abf2_str(MSG_UNKNOWN_CMD "*");
    } else {
        gatt_notify_abf2_str(MSG_UNKNOWN_CMD "*");
    }
}

void proto_sm_on_abf1(const uint8_t *data, size_t len) {
    if (!data || len == 0) {
        return;
    }
    set_state(SM_IDLE);

    for (size_t i = 0; i < len; i++) {
        char ch = (char)data[i];
        if (ch == '*') {
            s_sm.cmd_buf[s_sm.cmd_len] = '\0';
            s_sm.cmd_len = 0;
            dispatch_cmd(s_sm.cmd_buf);
            continue;
        }
        if (s_sm.cmd_len >= 7U) {
            ESP_LOGW(TAG, "Command buffer overflow (>8 bytes incl '*')");
            s_sm.cmd_len = 0;
            gatt_notify_abf2_str(MSG_CMD_TOO_LONG "*");
            return;
        }
        s_sm.cmd_buf[s_sm.cmd_len++] = ch;
    }
}

void proto_sm_on_abf3(const uint8_t *data, size_t len) {
    if (!data || len == 0) {
        return;
    }
    if (len == 6U && memcmp(data, CMD_ESP_VERSION "*", 6U) == 0) {
        ESP_LOGI(TAG, "ABF3 command: BLE01* -> %s", MSG_ESP_VERSION);
        gatt_notify_abf2_str(MSG_ESP_VERSION);
    } else {
        ESP_LOGW(TAG, "ABF3 ignored (%u B)", (unsigned)len);
    }
}
