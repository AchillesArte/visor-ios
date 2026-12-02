#include "visor_bluetooth.h"
#ifdef _WIN32
#include <winsock2.h>
#include <ws2bth.h>
#include <windows.h>
#include <bluetoothapis.h>
#include <string.h>
#include <combaseapi.h>

int visor_bt_radio_present(void) {
    BLUETOOTH_FIND_RADIO_PARAMS params = { sizeof(params) };
    HANDLE radio = NULL;
    HBLUETOOTH_RADIO_FIND find = BluetoothFindFirstRadio(&params, &radio);
    if (find == NULL) return 0;
    CloseHandle(radio);
    BluetoothFindRadioClose(find);
    return 1;
}

int visor_bt_is_paired(uint64_t address) {
    BLUETOOTH_DEVICE_INFO info;
    memset(&info, 0, sizeof(info));
    info.dwSize = sizeof(info);
    info.Address.ullLong = address;
    DWORD rc = BluetoothGetDeviceInfo(NULL, &info);
    if (rc == ERROR_NOT_FOUND) return 0;
    if (rc != ERROR_SUCCESS) return -(int)rc;
    return info.fAuthenticated ? 1 : 0;
}

static GUID visor_guid(const uint8_t *u) {
    GUID g;
    /* GUID fields are little-endian in memory; the UUID bytes are big-endian. */
    g.Data1 = ((unsigned long)u[0] << 24) | ((unsigned long)u[1] << 16) | ((unsigned long)u[2] << 8) | u[3];
    g.Data2 = (unsigned short)((u[4] << 8) | u[5]);
    g.Data3 = (unsigned short)((u[6] << 8) | u[7]);
    memcpy(g.Data4, u + 8, 8);
    return g;
}

void visor_bt_guid_text(const uint8_t *u, char *out) {
    GUID g = visor_guid(u);
    WCHAR w[40];
    int n = StringFromGUID2(&g, w, 40);
    int i;
    for (i = 0; i < n && i < 38; i++) out[i] = (char)w[i];
    out[i] = 0;
}

uintptr_t visor_bt_rfcomm_connect(uint64_t address, const uint8_t *u, int *error) {
    WSADATA wsa;
    WSAStartup(MAKEWORD(2, 2), &wsa);
    SOCKET s = socket(AF_BTH, SOCK_STREAM, BTHPROTO_RFCOMM);
    if (s == INVALID_SOCKET) { *error = WSAGetLastError(); return UINTPTR_MAX; }
    SOCKADDR_BTH sa;
    memset(&sa, 0, sizeof(sa));
    sa.addressFamily = AF_BTH;
    sa.btAddr = address;
    sa.serviceClassId = visor_guid(u);
    sa.port = 0; /* SDP lookup by service class */
    if (connect(s, (struct sockaddr *)&sa, sizeof(sa)) == SOCKET_ERROR) {
        *error = WSAGetLastError();
        closesocket(s);
        return UINTPTR_MAX;
    }
    *error = 0;
    return (uintptr_t)s;
}
#else
int visor_bt_radio_present(void) { return 0; }
int visor_bt_is_paired(uint64_t address) { (void)address; return 0; }
void visor_bt_guid_text(const uint8_t *uuid16, char *out) { (void)uuid16; out[0] = 0; }
uintptr_t visor_bt_rfcomm_connect(uint64_t address, const uint8_t *uuid16, int *error) {
    (void)address; (void)uuid16; *error = -1; return (uintptr_t)-1;
}
#endif
