#ifndef VISOR_WIFIDIRECT_H
#define VISOR_WIFIDIRECT_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Returns a WinRT HRESULT. Probe activates the API without starting a publisher. */
int32_t visor_wfd_probe(uint32_t *local_wlan_interfaces);
int32_t visor_wfd_open(void **publisher);
int32_t visor_wfd_start(void *publisher, const uint16_t *ssid, const uint16_t *passphrase);
int32_t visor_wfd_status(void *publisher, int32_t *status);
int32_t visor_wfd_credentials(void *publisher, uint16_t *ssid33, uint16_t *passphrase65);
int32_t visor_wfd_stop(void *publisher);
void visor_wfd_close(void *publisher);
#ifdef __cplusplus
}
#endif
#endif
