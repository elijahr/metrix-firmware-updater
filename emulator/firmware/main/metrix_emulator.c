#include "esp_ota_stub.h"
#include "gatt_svc.h"
#include "proto_const.h"
#include "proto_sm.h"

#include <assert.h>
#include <inttypes.h>

#include "esp_err.h"
#include "esp_log.h"
#include "nimble/nimble_port.h"
#include "nvs_flash.h"

static const char *TAG = "metrix_emu";

void app_main(void) {
    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES || ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_ERROR_CHECK(nvs_flash_erase());
        ret = nvs_flash_init();
    }
    ESP_ERROR_CHECK(ret);

    ESP_LOGI(TAG, "=== Metrix Reader Gen 2 Emulator starting ===");
    ESP_LOGI(TAG, "Advertising name: '%s' | Static passkey: %06u",
             METRIX_DEVICE_NAME, METRIX_STATIC_PASSKEY);
    ESP_LOGI(TAG, "USB-serial logs active for commands, 256 B stream boundaries, and transitions");

    proto_sm_init();
    esp_ota_stub_init();

    ret = nimble_port_init();
    if (ret != ESP_OK) {
        ESP_LOGE(TAG, "nimble_port_init failed: %s", esp_err_to_name(ret));
        return;
    }

    int rc = gatt_svc_init();
    assert(rc == 0);

    gatt_svc_start();
    ESP_LOGI(TAG, "NimBLE GATT server started (service 0x%04X)", METRIX_SVC_UUID16);
}
