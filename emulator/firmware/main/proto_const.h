#ifndef METRIX_PROTO_CONST_H
#define METRIX_PROTO_CONST_H

#include <stdint.h>

/* Primary service & characteristics (mirrors src/metrix/constants.nim) */
#define METRIX_SVC_UUID16        0xABF0
#define METRIX_CHR_ABF1_UUID16   0xABF1  /* SPP in  -> STM32 (read + write-no-rsp) */
#define METRIX_CHR_ABF2_UUID16   0xABF2  /* SPP out <- STM32 (read + notify) */
#define METRIX_CHR_ABF3_UUID16   0xABF3  /* command BLE01* (read + write-no-rsp) */
#define METRIX_CHR_ABF4_UUID16   0xABF4  /* unused notify characteristic */

/* Non-base 128-bit UUIDs (little-endian memory order) */
#define METRIX_CHR_ABF5_UUID128_BYTES \
    0xf5, 0xab, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, \
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
#define METRIX_CHR_ABF6_UUID128_BYTES \
    0xf6, 0xab, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, \
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00

/* Advertising, SN, and test security parameters (esp32_ble_ota-v1.0.6 §3.4) */
#define METRIX_READER_SN         "R211123B123456"
#define METRIX_DEVICE_NAME       "Metrix Reader 3456"
#define METRIX_STATIC_PASSKEY    123456U

/* Command tokens (terminated by '*') */
#define CMD_APP_VERSION          "CMD17"
#define CMD_META_REPORT          "CMD10"
#define CMD_ESP_VERSION          "BLE01"
#define CMD_UNLOCK               "CMD98"
#define CMD_LOCK                 "CMD97"
#define CMD_FIRMWARE             "CMD03"
#define CMD_REBOOT               "CMD04"
#define CMD_ASSAY                "CMD02"
#define CMD_CHIP                 "CMD01"
#define CMD_MOD00                "MOD00"
#define CMD_MOD01                "MOD01"
#define CMD_MOD02                "MOD02"
#define CMD_MOD03                "MOD03"

/* Exact payload sizes and ESP32 OTA magic */
#define STM32_APP_SIZE           196608U
#define STM32_CONFIG_SIZE        32768U
#define ESP_IMAGE_MAGIC          0xE9U
#define ESP_OTA_BEGIN            0x00U
#define ESP_OTA_END              0x03U

/* Device-emitted BLE (huart6) ACK tokens and wired (huart2) log templates */
#define MSG_ESP_VERSION          "v1.0.6"
#define MSG_OLD_MCU_VERSION      "v1.0.1"
#define MSG_NEW_MCU_VERSION      "v2.0.0"
#define MSG_ACK01                "ACK01"
#define MSG_ACK02                "ACK02"
#define MSG_ACK03                "ACK03"
#define MSG_ACK04                "ACK04"
#define MSG_ACK05                "ACK05"
#define MSG_UNLOCKED             "Unlocked"
#define MSG_LOCKED               "Locked"
#define MSG_READER_IS_LOCKED     "Reader is locked"
#define MSG_CMD_TOO_LONG         "Command too long, please re-send!"
#define MSG_UNKNOWN_CMD          "Unknown OTA request"
#define MSG_CLEANUP              "Clean up old firmware"
#define MSG_PROMPT_FIRMWARE      "Please send new firmware file..."
#define MSG_PROMPT_ASSAY         "Please send assay manager configuration file..."
#define MSG_PROMPT_CHIP          "Please send chip selection configuration file..."
#define MSG_RECEIVED_FMT         "Received %s file size %u bytes."
#define MSG_FW_SUCCESS           "Firmware updated successfully!"
#define MSG_CFG_SUCCESS          "Config updated successfully!"
#define MSG_BOOT_INFO_SUCCESS    "Boot info updated successfully!"
#define MSG_FW_INCOMPLETE        "Firmware file is incomplete"
#define MSG_CFG_INCOMPLETE       "Config file is incomplete"
#define MSG_FW_OVERSIZE          "Firmware file size exceeds 192KB"
#define MSG_CFG_OVERSIZE         "Config exceeds 32KB"
#define MSG_FLASH_ERROR          "Failed to write to MCU FLASH"

#endif /* METRIX_PROTO_CONST_H */
