#ifndef VISOR_BLUETOOTH_H
#define VISOR_BLUETOOTH_H
#include <stdint.h>

/* Classic Bluetooth on Windows: Winsock AF_BTH for RFCOMM, bthprops for the radio and the pairing list.
   Empty on other platforms (iOS uses its own backend). */

/* 0 = no radio found (off, or none), 1 = a radio is present. */
int visor_bt_radio_present(void);

/* 1 = paired (authenticated) with this PC, 0 = known but not paired or not known, negative = Win32 error. */
int visor_bt_is_paired(uint64_t address);

/* Opens RFCOMM to the service class [uuid16] (16 bytes, RFC 4122 order) on [address]; SDP picks the channel.
   Returns the SOCKET as uintptr_t, or UINTPTR_MAX with *error = the WSA error. */
uintptr_t visor_bt_rfcomm_connect(uint64_t address, const uint8_t *uuid16, int *error);

/* The GUID visor_bt_rfcomm_connect puts in SOCKADDR_BTH, as Windows prints it ({XXXXXXXX-...}), into out[39]. */
void visor_bt_guid_text(const uint8_t *uuid16, char *out);

#endif
