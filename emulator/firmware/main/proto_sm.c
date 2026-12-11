#include "proto_sm.h"
#include "gatt_svc.h"
#include "proto_const.h"

#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"

static const char *TAG = "metrix_sm";
static const uint64_t STREAM_INACTIVITY_US = 4000000ULL; /* 4 s -> incomplete */

typedef enum {
    SM_IDLE = 0,
    SM_STREAM_FW = 1,
    SM_STREAM_ASSAY = 2,
    SM_STREAM_CHIP = 3,
} sm_state_t;

typedef struct {
    sm_state_t state;
    const char *kind_label;
    const char *prompt;
    const char *oversize_msg;
    const char *incomplete_msg;
    const char *success_msg;
    uint32_t target_size;
    bool emit_boot_info;
} stream_spec_t;

static const stream_spec_t SPEC_FW = {
    .state = SM_STREAM_FW,
    .kind_label = "firmware",
    .prompt = MSG_PROMPT_FIRMWARE "*",
    .oversize_msg = MSG_FW_OVERSIZE "*",
    .incomplete_msg = MSG_FW_INCOMPLETE "*",
    .success_msg = MSG_FW_SUCCESS "*",
    .target_size = STM32_APP_SIZE,
    .emit_boot_info = true,
};

static const stream_spec_t SPEC_ASSAY = {
    .state = SM_STREAM_ASSAY,
    .kind_label = "config",
    .prompt = MSG_PROMPT_ASSAY "*",
    .oversize_msg = MSG_CFG_OVERSIZE "*",
    .incomplete_msg = MSG_CFG_INCOMPLETE "*",
    .success_msg = MSG_CFG_SUCCESS "*",
    .target_size = STM32_CONFIG_SIZE,
    .emit_boot_info = false,
};

static const stream_spec_t SPEC_CHIP = {
    .state = SM_STREAM_CHIP,
    .kind_label = "config",
    .prompt = MSG_PROMPT_CHIP "*",
    .oversize_msg = MSG_CFG_OVERSIZE "*",
    .incomplete_msg = MSG_CFG_INCOMPLETE "*",
    .success_msg = MSG_CFG_SUCCESS "*",
    .target_size = STM32_CONFIG_SIZE,
    .emit_boot_info = false,
};

static struct {
    bool locked;
    bool applied;
    bool applied_chip;
    bool applied_assay;
    bool staged_fw;
    sm_state_t state;
    const stream_spec_t *spec;
    uint32_t byte_count;
    uint32_t last_logged_block;
    char cmd_buf[16];
    size_t cmd_len;
} s_sm;

static SemaphoreHandle_t s_sm_mutex = NULL;
static esp_timer_handle_t s_stream_timer = NULL;

static const char *state_name(sm_state_t st) {
    switch (st) {
    case SM_IDLE: return "IDLE";
    case SM_STREAM_FW: return "STREAM_FW";
    case SM_STREAM_ASSAY: return "STREAM_ASSAY";
    case SM_STREAM_CHIP: return "STREAM_CHIP";
    default: return "UNKNOWN";
    }
}

static void set_state_locked(sm_state_t next) {
    if (s_sm.state != next) {
        ESP_LOGI(TAG, "State transition: %s -> %s", state_name(s_sm.state), state_name(next));
        s_sm.state = next;
    }
}

static void stop_stream_timer(void) {
    if (s_stream_timer) {
        esp_timer_stop(s_stream_timer);
    }
}

static void restart_stream_timer(void) {
    if (s_stream_timer) {
        esp_timer_stop(s_stream_timer);
        esp_timer_start_once(s_stream_timer, STREAM_INACTIVITY_US);
    }
}

static void on_stream_timeout(void *arg) {
    (void)arg;
    const char *err_msg = NULL;
    uint32_t cnt = 0;

    if (s_sm_mutex) {
        xSemaphoreTake(s_sm_mutex, portMAX_DELAY);
    }
    if (s_sm.state != SM_IDLE && s_sm.spec && s_sm.byte_count < s_sm.spec->target_size) {
        cnt = s_sm.byte_count;
        err_msg = s_sm.spec->incomplete_msg;
        set_state_locked(SM_IDLE);
        s_sm.spec = NULL;
        s_sm.byte_count = 0;
        s_sm.last_logged_block = 0;
    }
    if (s_sm_mutex) {
        xSemaphoreGive(s_sm_mutex);
    }

    if (err_msg) {
        ESP_LOGW(TAG, "Stream timeout at %u B -> %s", (unsigned)cnt, err_msg);
        gatt_notify_abf2_str(err_msg);
    }
}

void proto_sm_init(void) {
    if (!s_sm_mutex) {
        s_sm_mutex = xSemaphoreCreateMutex();
    }
    if (!s_stream_timer) {
        const esp_timer_create_args_t args = {
            .callback = &on_stream_timeout,
            .arg = NULL,
            .dispatch_method = ESP_TIMER_TASK,
            .name = "sm_stream_tmo",
            .skip_unhandled_events = true,
        };
        ESP_ERROR_CHECK(esp_timer_create(&args, &s_stream_timer));
    }
    memset(&s_sm, 0, sizeof(s_sm));
    s_sm.locked = false;
    s_sm.state = SM_IDLE;
    ESP_LOGI(TAG, "Protocol SM initialized (locked=0, state=IDLE, SN=%s)", METRIX_READER_SN);
}

static void begin_stream(const stream_spec_t *spec) {
    if (s_sm_mutex) {
        xSemaphoreTake(s_sm_mutex, portMAX_DELAY);
    }
    if (s_sm.locked) {
        if (s_sm_mutex) {
            xSemaphoreGive(s_sm_mutex);
        }
        ESP_LOGW(TAG, "Rejected %s stream while locked", spec->kind_label);
        gatt_notify_abf2_str(MSG_READER_IS_LOCKED);
        return;
    }
    s_sm.spec = spec;
    s_sm.byte_count = 0;
    s_sm.last_logged_block = 0;
    set_state_locked(spec->state);
    restart_stream_timer();
    if (s_sm_mutex) {
        xSemaphoreGive(s_sm_mutex);
    }

    ESP_LOGI(TAG, "[huart2] %s", MSG_CLEANUP);
    ESP_LOGI(TAG, "[huart2] %s", spec->prompt);
    /* Real STM32 huart6 (flag=1) sends ACK05 after erasing target pages */
    gatt_notify_abf2_str(MSG_ACK05);
}

static void dispatch_cmd(const char *cmd) {
    if (cmd[0] == '\0') {
        ESP_LOGD(TAG, "RX flush '*' ignored");
        return;
    }
    ESP_LOGI(TAG, "Command received: %s* (locked=%d)", cmd, (int)s_sm.locked);

    if (strcmp(cmd, CMD_UNLOCK) == 0) {
        if (s_sm_mutex) xSemaphoreTake(s_sm_mutex, portMAX_DELAY);
        s_sm.locked = false;
        if (s_sm_mutex) xSemaphoreGive(s_sm_mutex);
        ESP_LOGI(TAG, "[huart2] ^^^^^Reader unlocked...");
        gatt_notify_abf2_str(MSG_ACK01);
    } else if (strcmp(cmd, CMD_LOCK) == 0) {
        if (s_sm_mutex) xSemaphoreTake(s_sm_mutex, portMAX_DELAY);
        s_sm.locked = true;
        if (s_sm_mutex) xSemaphoreGive(s_sm_mutex);
        ESP_LOGI(TAG, "[huart2] ^^^^^Reader locked...");
        gatt_notify_abf2_str(MSG_ACK01);
    } else if (strcmp(cmd, CMD_APP_VERSION) == 0) {
        bool applied = false;
        bool applied_chip = false;
        bool applied_assay = false;
        if (s_sm_mutex) xSemaphoreTake(s_sm_mutex, portMAX_DELAY);
        applied = s_sm.applied;
        applied_chip = s_sm.applied_chip;
        applied_assay = s_sm.applied_assay;
        if (s_sm_mutex) xSemaphoreGive(s_sm_mutex);
        const char *mcu_v = applied ? MSG_NEW_MCU_VERSION : MSG_OLD_MCU_VERSION;
        const char *chip_v = applied_chip ? MSG_NEW_MCU_VERSION : MSG_OLD_MCU_VERSION;
        const char *assay_v = applied_assay ? MSG_NEW_MCU_VERSION : MSG_OLD_MCU_VERSION;
        char reply[160];
        snprintf(reply, sizeof(reply), "^%s/%s/2.2.0/%s/%s/822-00011^...\r\n",
                 METRIX_READER_SN, mcu_v, chip_v, assay_v);
        gatt_notify_abf2_str(reply);
        gatt_notify_abf2_str(MSG_ACK01);
    } else if (strcmp(cmd, CMD_META_REPORT) == 0) {
        bool applied = false;
        bool applied_chip = false;
        bool applied_assay = false;
        if (s_sm_mutex) xSemaphoreTake(s_sm_mutex, portMAX_DELAY);
        applied = s_sm.applied;
        applied_chip = s_sm.applied_chip;
        applied_assay = s_sm.applied_assay;
        if (s_sm_mutex) xSemaphoreGive(s_sm_mutex);
        const char *mcu_v = applied ? MSG_NEW_MCU_VERSION : MSG_OLD_MCU_VERSION;
        const char *chip_v = applied_chip ? MSG_NEW_MCU_VERSION : MSG_OLD_MCU_VERSION;
        const char *assay_v = applied_assay ? MSG_NEW_MCU_VERSION : MSG_OLD_MCU_VERSION;
        char meta[512];
        snprintf(meta, sizeof(meta),
                 "PCBA - SN: B0000000001234\r\n"
                 "Reader - SN: %s\r\n"
                 "Device Name: Metrix Reader\r\n"
                 "MCU Firmware Version: %s\r\n"
                 "355 Firmware Version: 2.2.0\r\n"
                 "Chip Config Version: %s\r\n"
                 "Assay Manager Version: %s\r\n"
                 "Device meta data report done!\r\n",
                 METRIX_READER_SN, mcu_v, chip_v, assay_v);
        gatt_notify_abf2_str(meta);
        gatt_notify_abf2_str(MSG_ACK01);
    } else if (strcmp(cmd, CMD_FIRMWARE) == 0) {
        begin_stream(&SPEC_FW);
    } else if (strcmp(cmd, CMD_ASSAY) == 0) {
        begin_stream(&SPEC_ASSAY);
    } else if (strcmp(cmd, CMD_CHIP) == 0) {
        begin_stream(&SPEC_CHIP);
    } else if (strcmp(cmd, CMD_REBOOT) == 0) {
        bool staged = false;
        if (s_sm_mutex) {
            xSemaphoreTake(s_sm_mutex, portMAX_DELAY);
            staged = s_sm.staged_fw;
            if (staged) {
                s_sm.applied = true;
            }
            xSemaphoreGive(s_sm_mutex);
        }
        ESP_LOGI(TAG, "STM32 __NVIC_SystemReset() simulated (staged=%d -> applied=%d)",
                 (int)staged, (int)s_sm.applied);
        gatt_notify_abf2_str(MSG_ACK01);
    } else if (strcmp(cmd, CMD_MOD00) == 0 || strcmp(cmd, CMD_MOD01) == 0 ||
               strcmp(cmd, CMD_MOD02) == 0 || strcmp(cmd, CMD_MOD03) == 0) {
        int cur_status = 4;
        int req_status = 4;
        if (s_sm_mutex) {
            xSemaphoreTake(s_sm_mutex, portMAX_DELAY);
            cur_status = s_sm.locked ? 11 : 4;
            if (strcmp(cmd, CMD_MOD01) == 0) {
                req_status = 11;
            } else if (strcmp(cmd, CMD_MOD02) == 0) {
                req_status = 3;
            }
            if (cur_status == req_status) {
                /* switch_mode (0x0801c642) only switches when current status == req_status */
                s_sm.locked = (req_status == 11);
            }
            xSemaphoreGive(s_sm_mutex);
        }
        if (cur_status != req_status) {
            ESP_LOGW(TAG, "[huart2] Cannot switch mode now. Current status: %d, required status: %d",
                     cur_status, req_status);
            gatt_notify_abf2_str(MSG_ACK03);
        } else {
            ESP_LOGI(TAG, "[huart2] Current Mode: %s. Mode switched successfully!", cmd);
        }
    } else {
        ESP_LOGW(TAG, "[huart2] %s", MSG_UNKNOWN_CMD);
        gatt_notify_abf2_str(MSG_ACK04);
    }
}

static void handle_stream_bytes(size_t len) {
    const stream_spec_t *done_spec = NULL;
    const char *err_msg = NULL;
    uint32_t cnt = 0;
    bool complete = false;

    if (s_sm_mutex) {
        xSemaphoreTake(s_sm_mutex, portMAX_DELAY);
    }
    if (s_sm.state != SM_IDLE && s_sm.spec) {
        restart_stream_timer();
        s_sm.byte_count += (uint32_t)len;
        cnt = s_sm.byte_count;

        uint32_t blk = cnt / 256U;
        if (blk > s_sm.last_logged_block) {
            s_sm.last_logged_block = blk;
            ESP_LOGI(TAG, "Stream %s count=%u/%u B",
                     s_sm.spec->kind_label, (unsigned)cnt, (unsigned)s_sm.spec->target_size);
        }

        if (cnt > s_sm.spec->target_size) {
            stop_stream_timer();
            err_msg = s_sm.spec->oversize_msg;
            set_state_locked(SM_IDLE);
            s_sm.spec = NULL;
            s_sm.byte_count = 0;
            s_sm.last_logged_block = 0;
        } else if (cnt == s_sm.spec->target_size) {
            stop_stream_timer();
            done_spec = s_sm.spec;
            complete = true;
            if (s_sm.spec->state == SM_STREAM_FW) {
                s_sm.staged_fw = true;
                s_sm.applied = true;
            } else if (s_sm.spec->state == SM_STREAM_ASSAY) {
                s_sm.applied_assay = true;
            } else if (s_sm.spec->state == SM_STREAM_CHIP) {
                s_sm.applied_chip = true;
            }
            set_state_locked(SM_IDLE);
            s_sm.spec = NULL;
            s_sm.byte_count = 0;
            s_sm.last_logged_block = 0;
        }
    }
    if (s_sm_mutex) {
        xSemaphoreGive(s_sm_mutex);
    }

    if (err_msg) {
        ESP_LOGW(TAG, "Stream oversize at %u B -> %s", (unsigned)cnt, err_msg);
        gatt_notify_abf2_str(err_msg);
    } else if (complete && done_spec) {
        ESP_LOGI(TAG, "[huart2] Received %s file size %u bytes.",
                 done_spec->kind_label, (unsigned)cnt);
        ESP_LOGI(TAG, "[huart2] %s", done_spec->success_msg);
        if (done_spec->emit_boot_info) {
            ESP_LOGI(TAG, "[huart2] %s", MSG_BOOT_INFO_SUCCESS);
        }
        /* Real STM32 huart6 (flag=1) notifies ACK01 upon writing final block */
        gatt_notify_abf2_str(MSG_ACK01);
    }
}

void proto_sm_on_abf1(const uint8_t *data, size_t len) {
    if (!data || len == 0) {
        return;
    }

    bool streaming = false;
    if (s_sm_mutex) xSemaphoreTake(s_sm_mutex, portMAX_DELAY);
    streaming = (s_sm.state != SM_IDLE);
    if (s_sm_mutex) xSemaphoreGive(s_sm_mutex);

    if (streaming) {
        handle_stream_bytes(len);
        return;
    }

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
