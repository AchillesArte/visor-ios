#include "VisorImaging.h"

#ifdef _WIN32
#include <windows.h>
#include <wincodec.h>
#include <wrl/client.h>
#include <cstdlib>
#include <cstdio>
#include <memory>

using Microsoft::WRL::ComPtr;

namespace {
struct Apartment {
    HRESULT result = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~Apartment() { if (SUCCEEDED(result)) CoUninitialize(); }
    HRESULT factory(IWICImagingFactory **out) const {
        if (FAILED(result) && result != RPC_E_CHANGED_MODE) return result;
        return CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(out));
    }
};

HRESULT safePixelSize(UINT width, UINT height, UINT bytesPerPixel, UINT *length) {
    const uint64_t bytes = uint64_t(width) * height;
    if (!width || !height || bytes > UINT32_MAX / bytesPerPixel) return E_INVALIDARG;
    *length = UINT(bytes * bytesPerPixel);
    return S_OK;
}

HRESULT openFrame(IWICImagingFactory *factory, const wchar_t *file, IWICBitmapFrameDecode **out) {
    ComPtr<IWICBitmapDecoder> decoder;
    HRESULT h = factory->CreateDecoderFromFilename(file, nullptr, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &decoder);
    return FAILED(h) ? h : decoder->GetFrame(0, out);
}

void copyCameraTags(IWICImagingFactory *factory, const wchar_t *source, IWICMetadataQueryWriter *out) {
    if (!source) return;
    ComPtr<IWICBitmapFrameDecode> frame;
    ComPtr<IWICMetadataQueryReader> in;
    if (FAILED(openFrame(factory, source, &frame)) || FAILED(frame->GetMetadataQueryReader(&in))) return;
    for (const wchar_t *path : {
        L"/app1/ifd/{ushort=271}", L"/app1/ifd/{ushort=272}",
        L"/app1/ifd/exif/{ushort=33434}", L"/app1/ifd/exif/{ushort=33437}",
        L"/app1/ifd/exif/{ushort=34855}", L"/app1/ifd/exif/{ushort=37386}",
        L"/app1/ifd/exif/{ushort=41989}", L"/app1/ifd/exif/{ushort=34850}",
        L"/app1/ifd/exif/{ushort=37380}", L"/app1/ifd/exif/{ushort=37383}",
        L"/app1/ifd/exif/{ushort=41987}", L"/app1/ifd/exif/{ushort=37385}",
        L"/app1/ifd/exif/{ushort=37378}", L"/app1/ifd/exif/{ushort=37377}",
        L"/app1/ifd/exif/{ushort=37379}", L"/app1/ifd/exif/{ushort=42035}",
        L"/app1/ifd/exif/{ushort=42036}"
    }) {
        PROPVARIANT value{};
        if (SUCCEEDED(in->GetMetadataByName(path, &value))) out->SetMetadataByName(path, &value);
        PropVariantClear(&value);
    }
}

HRESULT setMetadata(IWICImagingFactory *factory, IWICBitmapFrameEncode *frame, const wchar_t *source,
                    UINT width, UINT height, const VisorExifText *tags, UINT count) {
    ComPtr<IWICMetadataQueryWriter> out;
    HRESULT h = frame->GetMetadataQueryWriter(&out);
    if (FAILED(h)) return h;
    copyCameraTags(factory, source, out.Get());
    for (UINT i = 0; i < count; ++i) {
        PROPVARIANT value{};
        ULARGE_INTEGER rational[3]{};
        if (wcscmp(tags[i].path, L"/app1/ifd/gps/{ushort=2}") == 0 ||
            wcscmp(tags[i].path, L"/app1/ifd/gps/{ushort=4}") == 0) {
            const int fields = std::sscanf(tags[i].value, "%lu/%lu,%lu/%lu,%lu/%lu",
                &rational[0].HighPart, &rational[0].LowPart, &rational[1].HighPart,
                &rational[1].LowPart, &rational[2].HighPart, &rational[2].LowPart);
            if (fields != 6) return E_INVALIDARG;
            value.vt = VT_VECTOR | VT_UI8;
            value.cauh.cElems = 3;
            value.cauh.pElems = rational;
        } else {
            value.vt = VT_LPSTR;
            value.pszVal = const_cast<char *>(tags[i].value);
        }
        h = out->SetMetadataByName(tags[i].path, &value);
        if (FAILED(h)) return h;
    }
    PROPVARIANT number{};
    number.vt = VT_UI2;
    number.uiVal = 1;
    if (FAILED(h = out->SetMetadataByName(L"/app1/ifd/{ushort=274}", &number))) return h;
    number.vt = VT_UI4;
    number.ulVal = width;
    if (FAILED(h = out->SetMetadataByName(L"/app1/ifd/exif/{ushort=40962}", &number))) return h;
    number.ulVal = height;
    return out->SetMetadataByName(L"/app1/ifd/exif/{ushort=40963}", &number);
}
} // namespace

int32_t visor_decode_image(const wchar_t *file, uint32_t *width, uint32_t *height, uint32_t **pixels) {
    Apartment com;
    ComPtr<IWICImagingFactory> factory;
    HRESULT h = com.factory(&factory);
    if (FAILED(h)) return h;
    ComPtr<IWICBitmapFrameDecode> frame;
    if (FAILED(h = openFrame(factory.Get(), file, &frame))) return h;
    UINT length;
    if (FAILED(h = frame->GetSize(width, height))) return h;
    if (FAILED(h = safePixelSize(*width, *height, 4, &length))) return h;
    ComPtr<IWICFormatConverter> convert;
    if (FAILED(h = factory->CreateFormatConverter(&convert))) return h;
    if (FAILED(h = convert->Initialize(frame.Get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone,
                                      nullptr, 0, WICBitmapPaletteTypeCustom))) return h;
    std::unique_ptr<void, decltype(&std::free)> memory(std::malloc(length), &std::free);
    if (!memory) return E_OUTOFMEMORY;
    if (FAILED(h = convert->CopyPixels(nullptr, *width * 4, length, static_cast<BYTE *>(memory.get())))) return h;
    *pixels = static_cast<uint32_t *>(memory.release());
    return S_OK;
}

int32_t visor_encode_jpeg(const wchar_t *file, uint32_t width, uint32_t height,
                         const uint32_t *pixels, float quality, const wchar_t *source,
                         const VisorExifText *tags, uint32_t count) {
    UINT length;
    HRESULT h = safePixelSize(width, height, 3, &length);
    if (FAILED(h)) return h;
    Apartment com;
    ComPtr<IWICImagingFactory> factory;
    if (FAILED(h = com.factory(&factory))) return h;
    ComPtr<IWICStream> stream;
    if (FAILED(h = factory->CreateStream(&stream))) return h;
    if (FAILED(h = stream->InitializeFromFilename(file, GENERIC_WRITE))) return h;
    ComPtr<IWICBitmapEncoder> enc;
    if (FAILED(h = factory->CreateEncoder(GUID_ContainerFormatJpeg, nullptr, &enc))) return h;
    if (FAILED(h = enc->Initialize(stream.Get(), WICBitmapEncoderNoCache))) return h;
    ComPtr<IWICBitmapFrameEncode> frame;
    ComPtr<IPropertyBag2> options;
    if (FAILED(h = enc->CreateNewFrame(&frame, &options))) return h;
    PROPBAG2 property{};
    wchar_t name[] = L"ImageQuality";
    property.pstrName = name;
    VARIANT value{};
    value.vt = VT_R4;
    value.fltVal = quality;
    if (FAILED(h = options->Write(1, &property, &value))) return h;
    if (FAILED(h = frame->Initialize(options.Get()))) return h;
    if (FAILED(h = frame->SetSize(width, height))) return h;
    WICPixelFormatGUID format = GUID_WICPixelFormat24bppBGR;
    if (FAILED(h = frame->SetPixelFormat(&format))) return h;
    if (format != GUID_WICPixelFormat24bppBGR) return E_NOTIMPL;
    if (FAILED(h = setMetadata(factory.Get(), frame.Get(), source, width, height, tags, count))) return h;

    std::unique_ptr<void, decltype(&std::free)> row(std::malloc(width * 3), &std::free);
    if (!row) return E_OUTOFMEMORY;
    BYTE *out = static_cast<BYTE *>(row.get());
    for (UINT y = 0; y < height; ++y) {
        for (UINT x = 0; x < width; ++x) {
            const uint32_t pixel = pixels[uint64_t(y) * width + x];
            out[x * 3] = BYTE(pixel);
            out[x * 3 + 1] = BYTE(pixel >> 8);
            out[x * 3 + 2] = BYTE(pixel >> 16);
        }
        if (FAILED(h = frame->WritePixels(1, width * 3, width * 3, out))) return h;
    }
    if (FAILED(h = frame->Commit())) return h;
    return enc->Commit();
}

void visor_image_free(void *allocation) { std::free(allocation); }
#endif
