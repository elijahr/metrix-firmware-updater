#ifndef METRIX_PROTO_SM_H
#define METRIX_PROTO_SM_H

#include <stddef.h>
#include <stdint.h>

/** Initialize the STM32 protocol state machine (starts locked, IDLE). */
void proto_sm_init(void);

/** Handle incoming BLE writes on ABF1 (STM32 commands or raw firmware/config stream). */
void proto_sm_on_abf1(const uint8_t *data, size_t len);

/** Handle incoming BLE writes on ABF3 (ESP32 BLE command BLE01*). */
void proto_sm_on_abf3(const uint8_t *data, size_t len);

#endif /* METRIX_PROTO_SM_H */
