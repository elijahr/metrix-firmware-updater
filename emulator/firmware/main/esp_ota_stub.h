#ifndef METRIX_ESP_OTA_STUB_H
#define METRIX_ESP_OTA_STUB_H

#include <stddef.h>
#include <stdint.h>

/** Initialize ESP32 self-OTA scratch stub. */
void esp_ota_stub_init(void);

/** Handle writes to ABF5 (OTA control: 0x00 begin, 0x03 end). */
void esp_ota_stub_on_abf5(const uint8_t *data, size_t len);

/** Handle writes to ABF6 (OTA data: faithfully models D1 uint8_t length cast). */
void esp_ota_stub_on_abf6(const uint8_t *data, size_t len);

#endif /* METRIX_ESP_OTA_STUB_H */
