#ifndef METRIX_GATT_SVC_H
#define METRIX_GATT_SVC_H

#include <stddef.h>
#include <stdint.h>

/** Initialize NimBLE GAP/GATT service 0xABF0 with characteristics ABF1..ABF6. */
int gatt_svc_init(void);

/** Configure NimBLE host callbacks, SM security parameters, and start host task. */
void gatt_svc_start(void);

/** Send a notification payload over ABF2 (encodes '##' fragments if > mtu-3). */
int gatt_notify_abf2(const uint8_t *data, size_t len);

/** Send a null-terminated string over ABF2. */
int gatt_notify_abf2_str(const char *msg);

/** Return current negotiated ATT MTU for active connection (or 23 if disconnected). */
uint16_t gatt_current_mtu(void);

#endif /* METRIX_GATT_SVC_H */
