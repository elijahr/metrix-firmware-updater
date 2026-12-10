idf_component_register(
    SRCS "metrix_emulator.c" "gatt_svc.c" "proto_sm.c" "esp_ota_stub.c"
    INCLUDE_DIRS "."
    REQUIRES bt nvs_flash esp_timer
)
