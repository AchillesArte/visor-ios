#include "visor_wifidirect.h"

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <roapi.h>
#include <wlanapi.h>
#include <winrt/Windows.Devices.WiFiDirect.h>
#include <winrt/Windows.Security.Credentials.h>
#include <algorithm>
#include <memory>

using namespace winrt;
using namespace winrt::Windows::Devices::WiFiDirect;

namespace {
class Apartment {
    HRESULT result;
public:
    Apartment() : result(RoInitialize(RO_INIT_MULTITHREADED)) {
        if (result != RPC_E_CHANGED_MODE) check_hresult(result);
    }
    ~Apartment() { if (SUCCEEDED(result)) RoUninitialize(); }
};

using Publisher = agile_ref<WiFiDirectAdvertisementPublisher>;

template<typename Action>
int32_t checked(Action action) noexcept {
    try {
        Apartment apartment;
        action();
        return S_OK;
    } catch (...) {
        return to_hresult();
    }
}

WiFiDirectAdvertisementPublisher publisher(void *handle) {
    return static_cast<Publisher *>(handle)->get();
}

void copy_text(const hstring &source, uint16_t *destination, size_t max) {
    if (source.size() >= max) throw hresult_invalid_argument();
    std::transform(source.begin(), source.end(), destination, [](wchar_t value) { return uint16_t(value); });
    destination[source.size()] = 0;
}
}

int32_t visor_wfd_probe(uint32_t *local_interfaces) {
    *local_interfaces = 0;
    return checked([&] {
        if (WiFiDirectDevice::GetDeviceSelector().empty()) throw hresult_error(E_FAIL);
        WiFiDirectAdvertisementPublisher local;
        (void)local.Advertisement().LegacySettings();
        DWORD version = 0;
        HANDLE client = nullptr;
        check_hresult(HRESULT_FROM_WIN32(WlanOpenHandle(2, nullptr, &version, &client)));
        PWLAN_INTERFACE_INFO_LIST interfaces = nullptr;
        const DWORD result = WlanEnumInterfaces(client, nullptr, &interfaces);
        if (interfaces) {
            *local_interfaces = interfaces->dwNumberOfItems;
            WlanFreeMemory(interfaces);
        }
        WlanCloseHandle(client, nullptr);
        check_hresult(HRESULT_FROM_WIN32(result));
    });
}

int32_t visor_wfd_open(void **handle) {
    *handle = nullptr;
    return checked([&] { *handle = new Publisher(WiFiDirectAdvertisementPublisher()); });
}

int32_t visor_wfd_start(void *handle, const uint16_t *ssid, const uint16_t *passphrase) {
    return checked([&] {
        auto owner = publisher(handle);
        auto advertisement = owner.Advertisement();
        advertisement.IsAutonomousGroupOwnerEnabled(true);
        auto network = advertisement.LegacySettings();
        network.IsEnabled(true);
        if (ssid && passphrase) {
            network.Ssid(hstring(reinterpret_cast<const wchar_t *>(ssid)));
            auto credential = network.Passphrase();
            credential.Password(hstring(reinterpret_cast<const wchar_t *>(passphrase)));
            network.Passphrase(credential);
        }
        owner.Start();
    });
}

int32_t visor_wfd_status(void *handle, int32_t *status) {
    return checked([&] { *status = static_cast<int32_t>(publisher(handle).Status()); });
}

int32_t visor_wfd_credentials(void *handle, uint16_t *ssid, uint16_t *passphrase) {
    return checked([&] {
        auto network = publisher(handle).Advertisement().LegacySettings();
        copy_text(network.Ssid(), ssid, 33);
        copy_text(network.Passphrase().Password(), passphrase, 65);
    });
}

int32_t visor_wfd_stop(void *handle) {
    return checked([&] { publisher(handle).Stop(); });
}

void visor_wfd_close(void *handle) {
    std::unique_ptr<Publisher> owner(static_cast<Publisher *>(handle));
    if (!owner) return;
    (void)visor_wfd_stop(handle);
}
#endif
