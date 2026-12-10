#include "esp_ota_stub.h"
#include "proto_const.h"

#include <stdbool.h>
#include <string.h>

#include "esp_log.h"
#include "esp_system.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

static const char *TAG = "metrix_ota";

static uint8_t scratch[65536];
static size_t scratch_len = 0;
static size_t last_logged_block = 0;
static bool ota_active = false;

void esp_ota_stub_init(void) {
    scratch_len = 0;
    last_logged_block = 0;
    ota_active = false;
    ESP_LOGI(TAG, "ESP OTA stub initialized (idle)");
}

void esp_ota_stub_on_abf5(const uint8_t *data, size_t len) {
    if (!data || len != 1U) {
        ESP_LOGW(TAG, "ABF5 ignored (len=%u)", (unsigned)len);
        return;
    }

    uint8_t op = data[0];
    if (op == ESP_OTA_BEGIN) {
        scratch_len = 0;
        last_logged_block = 0;
        ota_active = true;
        ESP_LOGI(TAG, "OTA state transition: IDLE -> RECEIVING (ABF5=0x00)");
    } else if (op == ESP_OTA_END) {
        bool ok = (scratch_len > 0U && scratch[0] == ESP_IMAGE_MAGIC);
        ESP_LOGI(TAG, "OTA end (ABF5=0x03): total=%u B first=0x%02x verdict=%s",
                 (unsigned)scratch_len,
                 scratch_len > 0U ? scratch[0] : 0U,
                 ok ? "VALID_0xE9" : "REJECTED");
        ESP_LOGI(TAG, "Prepare to restart system! (restarts on both success and failure, D7)");
        ota_active = false;
        vTaskDelay(pdMS_TO_TICKS(100));
        esp_restart();
    } else {
        ESP_LOGW(TAG, "ABF5 unknown opcode 0x%02x", op);
    }
}

void esp_ota_stub_on_abf6(const uint8_t *data, size_t len) {
    if (!ota_active || !data) {
        ESP_LOGW(TAG, "ABF6 write ignored while OTA inactive (len=%u)", (unsigned)len);
        return;
    }

    uint8_t n = (uint8_t)len;          // D1: length cast to uint8_t (OBSERVED defect)
    if (len > 255U) {
        ESP_LOGW(TAG, "D1 length truncation: len=%u -> uint8_t n=%u",
                 (unsigned)len, (unsigned)n);
    }
    if (scratch_len + n <= sizeof(scratch)) {
        memcpy(scratch + scratch_len, data, n);
    } else if (n > 0U) {
        memcpy(scratch + 256U + (scratch_len % (sizeof(scratch) - 512U)), data, n);
    }
    scratch_len += n;                   // a >255 app write silently truncates here

    size_t blk = scratch_len / 256U;
    if (blk > last_logged_block) {
        last_logged_block = blk;
        ESP_LOGI(TAG, "OTA scratch count=%u B", (unsigned)scratch_len);
    }
}
