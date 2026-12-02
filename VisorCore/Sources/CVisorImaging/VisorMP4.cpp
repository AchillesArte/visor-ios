#include "VisorImaging.h"

#ifdef _WIN32
#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <wrl/client.h>
#include <cstring>
#include <cstdlib>
#include <memory>
#include <new>

using Microsoft::WRL::ComPtr;

namespace {
struct COMScope {
    HRESULT status = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~COMScope() { if (SUCCEEDED(status)) CoUninitialize(); }
    HRESULT result() const { return status == RPC_E_CHANGED_MODE ? S_OK : status; }
};

HRESULT addTrack(IMFSinkWriter *writer, IMFMediaType *type, DWORD *track) {
    HRESULT h = writer->AddStream(type, track);
    return FAILED(h) ? h : writer->SetInputMediaType(*track, type, nullptr);
}

HRESULT createVideoType(UINT width, UINT height, const BYTE *config, UINT size, IMFMediaType **out) {
    ComPtr<IMFMediaType> media;
    HRESULT h = MFCreateMediaType(&media);
    if (FAILED(h)) return h;
    if (FAILED(h = media->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video))) return h;
    if (FAILED(h = media->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264))) return h;
    if (FAILED(h = MFSetAttributeSize(media.Get(), MF_MT_FRAME_SIZE, width, height))) return h;
    if (FAILED(h = media->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive))) return h;
    if (FAILED(h = MFSetAttributeRatio(media.Get(), MF_MT_FRAME_RATE, 30, 1))) return h;
    if (FAILED(h = MFSetAttributeRatio(media.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1))) return h;
    if (FAILED(h = media->SetBlob(MF_MT_MPEG_SEQUENCE_HEADER, config, size))) return h;
    return media.CopyTo(out);
}

HRESULT createAudioType(UINT rate, UINT channels, const BYTE *asc, UINT size, IMFMediaType **out) {
    ComPtr<IMFMediaType> media;
    HRESULT h = MFCreateMediaType(&media);
    if (FAILED(h)) return h;
    if (FAILED(h = media->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio))) return h;
    if (FAILED(h = media->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_AAC))) return h;
    if (FAILED(h = media->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, rate))) return h;
    if (FAILED(h = media->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, channels))) return h;
    if (FAILED(h = media->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16))) return h;
    // HEAACWAVEINFO tail: raw payload type, unknown profile/level, zero reserved fields.
    BYTE user[12 + 64] = {0, 0, 0xfe, 0};
    if (size > 64) return E_INVALIDARG;
    if (size) std::memcpy(user + 12, asc, size);
    if (FAILED(h = media->SetBlob(MF_MT_USER_DATA, user, 12 + size))) return h;
    return media.CopyTo(out);
}
} // namespace

struct VisorMP4 {
    ComPtr<IMFSinkWriter> sink;
    DWORD picture = 0, sound = 0;
    bool started = false, audio = false;
    ~VisorMP4() {
        sink.Reset();
        if (started) MFShutdown();
    }
};

int32_t visor_mp4_open(const wchar_t *file, uint32_t width, uint32_t height,
                       const uint8_t *config, uint32_t configSize, uint32_t audioRate, uint32_t audioChannels,
                       const uint8_t *asc, uint32_t ascSize, VisorMP4 **out) {
    COMScope com;
    HRESULT h = com.result();
    if (FAILED(h)) return h;
    std::unique_ptr<VisorMP4> writer(new(std::nothrow) VisorMP4);
    if (!writer) return E_OUTOFMEMORY;
    if (FAILED(h = MFStartup(MF_VERSION))) return h;
    writer->started = true;

    ComPtr<IMFAttributes> options;
    if (FAILED(h = MFCreateAttributes(&options, 2))) return h;
    if (FAILED(h = options->SetUINT32(MF_READWRITE_DISABLE_CONVERTERS, TRUE))) return h;
    if (FAILED(h = options->SetUINT32(MF_SINK_WRITER_DISABLE_THROTTLING, TRUE))) return h;
    if (FAILED(h = MFCreateSinkWriterFromURL(file, nullptr, options.Get(), &writer->sink))) return h;
    ComPtr<IMFMediaType> video;
    if (FAILED(h = createVideoType(width, height, config, configSize, &video))) return h;
    if (FAILED(h = addTrack(writer->sink.Get(), video.Get(), &writer->picture))) return h;
    if (audioRate) {
        ComPtr<IMFMediaType> audio;
        if (FAILED(h = createAudioType(audioRate, audioChannels, asc, ascSize, &audio))) return h;
        if (FAILED(h = addTrack(writer->sink.Get(), audio.Get(), &writer->sound))) return h;
        writer->audio = true;
    }
    if (FAILED(h = writer->sink->BeginWriting())) return h;
    *out = writer.release();
    return S_OK;
}

int32_t visor_mp4_sample(VisorMP4 *writer, uint32_t audio, const uint8_t *bytes, uint32_t size,
                         int64_t ptsUs, int64_t durationUs, uint32_t key) {
    if (!writer || !size || (audio && !writer->audio) ||
        ptsUs < 0 || ptsUs > INT64_MAX / 10 || durationUs < 0 || durationUs > INT64_MAX / 10) return E_INVALIDARG;
    COMScope com;
    HRESULT h = com.result();
    if (FAILED(h)) return h;
    ComPtr<IMFMediaBuffer> buffer;
    if (FAILED(h = MFCreateMemoryBuffer(size, &buffer))) return h;
    BYTE *out = nullptr;
    if (FAILED(h = buffer->Lock(&out, nullptr, nullptr))) return h;
    std::memcpy(out, bytes, size);
    if (FAILED(h = buffer->Unlock())) return h;
    if (FAILED(h = buffer->SetCurrentLength(size))) return h;
    ComPtr<IMFSample> sample;
    if (FAILED(h = MFCreateSample(&sample))) return h;
    if (FAILED(h = sample->AddBuffer(buffer.Get()))) return h;
    if (FAILED(h = sample->SetSampleTime(ptsUs * 10))) return h;
    if (FAILED(h = sample->SetSampleDuration(durationUs * 10))) return h;
    if (key && FAILED(h = sample->SetUINT32(MFSampleExtension_CleanPoint, TRUE))) return h;
    return writer->sink->WriteSample(audio ? writer->sound : writer->picture, sample.Get());
}

int32_t visor_mp4_finish(VisorMP4 *writer) {
    if (!writer) return E_INVALIDARG;
    COMScope com;
    HRESULT h = com.result();
    return FAILED(h) ? h : writer->sink->Finalize();
}

void visor_mp4_close(VisorMP4 *writer) {
    COMScope com;
    delete writer;
}
struct VisorClip {
    ComPtr<IMFSourceReader> source;
    bool started = false, decode = false;
    ~VisorClip() {
        source.Reset();
        if (started) MFShutdown();
    }
};

namespace {
constexpr DWORD videoStream = MF_SOURCE_READER_FIRST_VIDEO_STREAM;

HRESULT selectVideo(IMFSourceReader *reader, bool decode) {
    HRESULT h = reader->SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS, FALSE);
    if (FAILED(h)) return h;
    if (FAILED(h = reader->SetStreamSelection(videoStream, TRUE))) return h;
    if (!decode) return S_OK;
    ComPtr<IMFMediaType> format;
    if (FAILED(h = MFCreateMediaType(&format))) return h;
    if (FAILED(h = format->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video))) return h;
    if (FAILED(h = format->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32))) return h;
    return reader->SetCurrentMediaType(videoStream, nullptr, format.Get());
}

void copyRows(uint32_t *out, UINT width, UINT height, const BYTE *row, LONG stride) {
    for (UINT y = 0; y < height; ++y) {
        std::memcpy(out, row, size_t(width) * 4);
        for (UINT x = 0; x < width; ++x) out[x] |= 0xff000000;
        out += width;
        if (y + 1 < height) row += stride;
    }
}

HRESULT pixelsFromBuffer(IMFMediaBuffer *buffer, UINT width, UINT height, LONG stride, uint32_t *out) {
    LONG pitch = 0;
    BYTE *first = nullptr;
    ComPtr<IMF2DBuffer> surface;
    HRESULT h = buffer->QueryInterface(IID_PPV_ARGS(&surface));
    if (SUCCEEDED(h) && SUCCEEDED(surface->Lock2D(&first, &pitch))) {
        copyRows(out, width, height, first, pitch);
        return surface->Unlock2D();
    }
    DWORD size = 0;
    if (FAILED(h = buffer->Lock(&first, nullptr, &size))) return h;
    const uint64_t pitchBytes = stride < 0 ? -int64_t(stride) : stride;
    if (pitchBytes < uint64_t(width) * 4 || pitchBytes * height > size) {
        buffer->Unlock();
        return E_INVALIDARG;
    }
    if (stride < 0) first += pitchBytes * (height - 1);
    copyRows(out, width, height, first, stride);
    return buffer->Unlock();
}

HRESULT decodeSample(IMFSourceReader *reader, IMFSample *sample, UINT *width, UINT *height, uint32_t **out) {
    ComPtr<IMFMediaType> media;
    HRESULT h = reader->GetCurrentMediaType(videoStream, &media);
    if (FAILED(h)) return h;
    if (FAILED(h = MFGetAttributeSize(media.Get(), MF_MT_FRAME_SIZE, width, height))) return h;
    if (!*width || !*height || uint64_t(*width) * *height > UINT32_MAX / 4) return E_INVALIDARG;
    UINT32 rawStride = 0;
    LONG stride = 0;
    if (SUCCEEDED(media->GetUINT32(MF_MT_DEFAULT_STRIDE, &rawStride))) {
        stride = LONG(rawStride);
    } else if (FAILED(h = MFGetStrideForBitmapInfoHeader(MFVideoFormat_RGB32.Data1, *width, &stride))) {
        return h;
    }
    ComPtr<IMFMediaBuffer> buffer;
    if (FAILED(h = sample->ConvertToContiguousBuffer(&buffer))) return h;
    const size_t pixels = size_t(*width) * *height;
    std::unique_ptr<uint32_t, decltype(&std::free)> data(static_cast<uint32_t *>(std::malloc(pixels * 4)), &std::free);
    if (!data) return E_OUTOFMEMORY;
    if (FAILED(h = pixelsFromBuffer(buffer.Get(), *width, *height, stride, data.get()))) return h;
    *out = data.release();
    return S_OK;
}
} // namespace

int32_t visor_clip_open(const wchar_t *file, uint32_t decode, VisorClip **out) {
    COMScope com;
    HRESULT h = com.result();
    if (FAILED(h)) return h;
    std::unique_ptr<VisorClip> reader(new(std::nothrow) VisorClip);
    if (!reader) return E_OUTOFMEMORY;
    if (FAILED(h = MFStartup(MF_VERSION))) return h;
    reader->started = true;
    reader->decode = decode != 0;
    ComPtr<IMFAttributes> options;
    if (FAILED(h = MFCreateAttributes(&options, 3))) return h;
    if (FAILED(h = options->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, FALSE))) return h;
    if (FAILED(h = options->SetUINT32(MF_SOURCE_READER_DISABLE_DXVA, TRUE))) return h;
    if (FAILED(h = options->SetUINT32(MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, reader->decode))) return h;
    if (FAILED(h = MFCreateSourceReaderFromURL(file, options.Get(), &reader->source))) return h;
    if (FAILED(h = selectVideo(reader->source.Get(), reader->decode))) return h;
    *out = reader.release();
    return S_OK;
}

int32_t visor_clip_next(VisorClip *reader, int64_t *ptsUs, UINT *width, UINT *height, uint32_t **pixels, UINT *end) {
    if (!reader) return E_INVALIDARG;
    COMScope com;
    HRESULT h = com.result();
    if (FAILED(h)) return h;
    *end = 0;
    while (true) {
        DWORD flags = 0;
        LONGLONG pts = 0;
        ComPtr<IMFSample> sample;
        h = reader->source->ReadSample(videoStream, 0, nullptr, &flags, &pts, &sample);
        if (FAILED(h)) return h;
        if (flags & MF_SOURCE_READERF_ERROR) return E_FAIL;
        if (flags & MF_SOURCE_READERF_ENDOFSTREAM) { *end = 1; return S_OK; }
        if (!sample) continue;
        *ptsUs = pts / 10;
        if (!reader->decode) return S_OK;
        return decodeSample(reader->source.Get(), sample.Get(), width, height, pixels);
    }
}

void visor_clip_close(VisorClip *reader) {
    COMScope com;
    delete reader;
}


#endif
