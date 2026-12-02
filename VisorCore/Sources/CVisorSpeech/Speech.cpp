#include "CVisorSpeech.h"

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <sapi.h>
#include <wrl/client.h>
#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <cwchar>
#include <deque>
#include <mutex>
#include <string>

using Microsoft::WRL::ComPtr;
static_assert(sizeof(wchar_t) == sizeof(uint16_t));

namespace {
class Apartment {
public:
    const HRESULT status = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~Apartment() { if (SUCCEEDED(status)) CoUninitialize(); }
    bool ready() const { return SUCCEEDED(status) || status == RPC_E_CHANGED_MODE; }
};

template <typename T>
HRESULT create(REFCLSID cls, ComPtr<T> &object) {
    return CoCreateInstance(cls, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&object));
}

const WAVEFORMATEX mono16k = {WAVE_FORMAT_PCM, 1, 16000, 32000, 2, 16, 0};
constexpr size_t maxPcmBytes = 32000 * 10;

ComPtr<ISpObjectTokenCategory> category(const wchar_t *path) {
    ComPtr<ISpObjectTokenCategory> result;
    if (FAILED(create(CLSID_SpObjectTokenCategory, result)) ||
        FAILED(result->SetId(path, FALSE))) return {};
    return result;
}

std::wstring tokenLanguage(ISpObjectToken *token) {
    ComPtr<ISpDataKey> attributes;
    wchar_t *languages = nullptr;
    if (FAILED(token->OpenKey(L"Attributes", &attributes)) ||
        FAILED(attributes->GetStringValue(L"Language", &languages)) || !languages) return {};
    // The first ID is the token's primary language.
    const LCID id = static_cast<LCID>(wcstoul(languages, nullptr, 16));
    CoTaskMemFree(languages);
    wchar_t name[LOCALE_NAME_MAX_LENGTH] = {};
    return LCIDToLocaleName(id, name, LOCALE_NAME_MAX_LENGTH, 0) ? name : L"";
}

std::wstring languageOnly(const std::wstring &tag) {
    return tag.substr(0, tag.find(L'-'));
}

int languageMatch(const std::wstring &request, const std::wstring &candidate) {
    if (candidate.empty()) return 0;
    if (_wcsicmp(request.c_str(), candidate.c_str()) == 0) return 2;
    return _wcsicmp(languageOnly(request).c_str(), languageOnly(candidate).c_str()) == 0 ? 1 : 0;
}

struct BestToken {
    ComPtr<ISpObjectToken> token;
    int match = 0;
};

BestToken chooseToken(const wchar_t *path, const wchar_t *request) {
    BestToken best;
    auto source = category(path);
    ComPtr<IEnumSpObjectTokens> options;
    if (!source || FAILED(source->EnumTokens(nullptr, nullptr, &options))) return best;
    ComPtr<ISpObjectToken> candidate;
    while (options->Next(1, candidate.ReleaseAndGetAddressOf(), nullptr) == S_OK) {
        const int match = request && *request ? languageMatch(request, tokenLanguage(candidate.Get())) : 2;
        if (match > best.match) best = {candidate, match};
        if (match == 2) break;
    }
    return best;
}

int32_t synthesize(ISpVoice *voice, const wchar_t *text) {
    HRESULT status = voice->Speak(text, SPF_ASYNC | SPF_IS_NOT_XML, nullptr);
    if (FAILED(status)) return status;
    status = voice->WaitUntilDone(14000);
    if (status == S_FALSE) {
        voice->Speak(nullptr, SPF_ASYNC | SPF_PURGEBEFORESPEAK, nullptr);
        return HRESULT_FROM_WIN32(ERROR_TIMEOUT);
    }
    return status;
}

HRESULT copyPcm(IStream *pcm, int16_t **output, size_t *count) {
    STATSTG info = {};
    HRESULT status = pcm->Stat(&info, STATFLAG_NONAME);
    if (FAILED(status)) return status;
    const auto size = info.cbSize.QuadPart;
    if (!size || size > 32000ULL * 300 || size % 2) return E_FAIL;
    if (FAILED(status = pcm->Seek({}, STREAM_SEEK_SET, nullptr))) return status;
    auto *samples = static_cast<int16_t *>(malloc(static_cast<size_t>(size)));
    if (!samples) return E_OUTOFMEMORY;
    ULONG read = 0;
    status = pcm->Read(samples, static_cast<ULONG>(size), &read);
    if (FAILED(status) || read != size) { free(samples); return E_FAIL; }
    *output = samples;
    *count = read / 2;
    return S_OK;
}

void clearEvent(SPEVENT &event) {
    if (event.lParam && (event.elParamType == SPET_LPARAM_IS_OBJECT ||
                         event.elParamType == SPET_LPARAM_IS_TOKEN)) {
        reinterpret_cast<IUnknown *>(event.lParam)->Release();
    } else if (event.elParamType == SPET_LPARAM_IS_POINTER ||
               event.elParamType == SPET_LPARAM_IS_STRING) {
        CoTaskMemFree(reinterpret_cast<void *>(event.lParam));
    }
}
} // namespace

struct visor_speech_input final : IStream {
    std::atomic<ULONG> refs{1};
    std::atomic<bool> stopped{false};
    std::atomic<ULONGLONG> finishedAt{0};
    std::mutex mutex;
    std::condition_variable signal;
    std::deque<uint8_t> queue;
    std::atomic<bool> writable{false};
    ULONGLONG position = 0;

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void **result) override {
        if (!result) return E_POINTER;
        *result = nullptr;
        if (iid != IID_IUnknown && iid != IID_ISequentialStream && iid != IID_IStream) return E_NOINTERFACE;
        *result = static_cast<IStream *>(this);
        AddRef();
        return S_OK;
    }

    ULONG STDMETHODCALLTYPE AddRef() override { return ++refs; }
    ULONG STDMETHODCALLTYPE Release() override {
        const auto remaining = --refs;
        if (!remaining) delete this;
        return remaining;
    }

    HRESULT STDMETHODCALLTYPE Read(void *buffer, ULONG count, ULONG *received) override {
        if (received) *received = 0;
        if (!count) return S_OK;
        if (!buffer) return E_POINTER;
        const size_t target = std::min<size_t>(count, maxPcmBytes);
        std::unique_lock lock(mutex);
        signal.wait(lock, [&] { return stopped || finishedAt || queue.size() >= target; });
        if (stopped) return S_FALSE;
        const size_t take = std::min<size_t>(target, queue.size());
        std::copy_n(queue.begin(), take, static_cast<uint8_t *>(buffer));
        queue.erase(queue.begin(), queue.begin() + take);
        if (take) writable = true;
        position += take;
        if (received) *received = static_cast<ULONG>(take);
        return take == count ? S_OK : S_FALSE;
    }

    HRESULT STDMETHODCALLTYPE Seek(LARGE_INTEGER offset, DWORD origin, ULARGE_INTEGER *next) override {
        std::lock_guard lock(mutex);
        if ((origin == STREAM_SEEK_CUR && offset.QuadPart == 0) ||
            (origin == STREAM_SEEK_SET && offset.QuadPart >= 0 &&
             static_cast<ULONGLONG>(offset.QuadPart) == position)) {
            if (next) next->QuadPart = position;
            return S_OK;
        }
        return STG_E_INVALIDFUNCTION;
    }

    HRESULT STDMETHODCALLTYPE Stat(STATSTG *stats, DWORD flags) override {
        if (!stats) return E_POINTER;
        *stats = {};
        stats->type = STGTY_STREAM;
        stats->grfMode = STGM_READ;
        // While capture runs, the final length is unknown.
        std::lock_guard lock(mutex);
        stats->cbSize.QuadPart = finishedAt ? position + queue.size() : INT64_MAX;
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE Write(const void *, ULONG, ULONG *) override { return STG_E_ACCESSDENIED; }
    HRESULT STDMETHODCALLTYPE SetSize(ULARGE_INTEGER) override { return STG_E_ACCESSDENIED; }
    HRESULT STDMETHODCALLTYPE CopyTo(IStream *, ULARGE_INTEGER, ULARGE_INTEGER *, ULARGE_INTEGER *) override { return E_NOTIMPL; }
    HRESULT STDMETHODCALLTYPE Commit(DWORD) override { return E_NOTIMPL; }
    HRESULT STDMETHODCALLTYPE Revert() override { return E_NOTIMPL; }
    HRESULT STDMETHODCALLTYPE LockRegion(ULARGE_INTEGER, ULARGE_INTEGER, DWORD) override { return E_NOTIMPL; }
    HRESULT STDMETHODCALLTYPE UnlockRegion(ULARGE_INTEGER, ULARGE_INTEGER, DWORD) override { return E_NOTIMPL; }
    HRESULT STDMETHODCALLTYPE Clone(IStream **) override { return E_NOTIMPL; }
};

namespace {
HRESULT bindRecognitionInput(visor_speech_input *input, const wchar_t *language,
                             ComPtr<ISpRecognizer> &recognizer) {
    auto token = chooseToken(SPCAT_RECOGNIZERS, language);
    if (!token.match) return -1;
    HRESULT status = S_OK;
    ComPtr<ISpStream> stream;
    if (FAILED(status = create(CLSID_SpInprocRecognizer, recognizer)) ||
        FAILED(status = recognizer->SetRecognizer(token.token.Get())) ||
        FAILED(status = create(CLSID_SpStream, stream)) ||
        FAILED(status = stream->SetBaseStream(input, SPDFID_WaveFormatEx, &mono16k))) return status;
    return recognizer->SetInput(stream.Get(), TRUE);
}

HRESULT startDictation(ISpRecognizer *recognizer, bool partials, ComPtr<ISpRecoContext> &context,
                       ComPtr<ISpRecoGrammar> &grammar) {
    const ULONGLONG mask = SPFEI(SPEI_PHRASE_START) | SPFEI(SPEI_RECOGNITION) |
        SPFEI(SPEI_END_SR_STREAM) | (partials ? SPFEI(SPEI_HYPOTHESIS) : 0);
    HRESULT status = S_OK;
    if (FAILED(status = recognizer->CreateRecoContext(&context)) ||
        FAILED(status = context->SetNotifyWin32Event()) ||
        FAILED(status = context->SetInterest(mask, mask)) ||
        FAILED(status = context->CreateGrammar(1, &grammar)) ||
        FAILED(status = grammar->LoadDictation(nullptr, SPLO_STATIC)) ||
        FAILED(status = grammar->SetDictationState(SPRS_ACTIVE))) return status;
    return recognizer->SetRecoState(SPRST_ACTIVE);
}

void reportResult(const SPEVENT &event, visor_speech_report report, void *context) {
    auto *result = reinterpret_cast<ISpRecoResult *>(event.lParam);
    if (!result || event.elParamType != SPET_LPARAM_IS_OBJECT) return;
    wchar_t *text = nullptr;
    if (FAILED(result->GetText(SP_GETWHOLEPHRASE, SP_GETWHOLEPHRASE, TRUE, &text, nullptr))) return;
    SPPHRASE *phrase = nullptr;
    float confidence = 0;
    if (SUCCEEDED(result->GetPhrase(&phrase)) && phrase) {
        confidence = phrase->Rule.SREngineConfidence;
        CoTaskMemFree(phrase);
    }
    const auto kind = event.eEventId == SPEI_HYPOTHESIS ? visor_speech_partial : visor_speech_segment;
    report(context, kind, reinterpret_cast<const uint16_t *>(text), confidence);
    CoTaskMemFree(text);
}

bool receiveEvents(ISpRecoContext *sapi, visor_speech_report report, void *context) {
    SPEVENT event = {};
    while (sapi->GetEvents(1, &event, nullptr) == S_OK) {
        const auto kind = event.eEventId;
        if (kind == SPEI_PHRASE_START) report(context, visor_speech_begin, nullptr, 0);
        if (kind == SPEI_HYPOTHESIS || kind == SPEI_RECOGNITION) reportResult(event, report, context);
        clearEvent(event);
        if (kind == SPEI_END_SR_STREAM) return false;
    }
    return true;
}
} // namespace

int32_t visor_speech_has_voice() {
    const Apartment com;
    return com.ready() && chooseToken(SPCAT_VOICES, nullptr).match;
}

int32_t visor_speech_voice_support(const uint16_t *language) {
    const Apartment com;
    return com.ready() ? chooseToken(SPCAT_VOICES, reinterpret_cast<const wchar_t *>(language)).match : 0;
}

int32_t visor_speech_synthesize(const uint16_t *language, const uint16_t *text,
                               int16_t **samples, size_t *count) {
    const Apartment com;
    if (!com.ready()) return com.status;
    auto token = *language
        ? chooseToken(SPCAT_VOICES, reinterpret_cast<const wchar_t *>(language))
        : BestToken{};
    ComPtr<IStream> pcm;
    ComPtr<ISpStream> stream;
    ComPtr<ISpVoice> voice;
    HRESULT status = S_OK;
    if (FAILED(status = CreateStreamOnHGlobal(nullptr, TRUE, &pcm)) ||
        FAILED(status = create(CLSID_SpStream, stream)) ||
        FAILED(status = stream->SetBaseStream(pcm.Get(), SPDFID_WaveFormatEx, &mono16k)) ||
        FAILED(status = create(CLSID_SpVoice, voice))) return status;
    if (token.token && FAILED(status = voice->SetVoice(token.token.Get()))) return status;
    if (FAILED(status = voice->SetOutput(stream.Get(), FALSE))) return status;
    status = synthesize(voice.Get(), reinterpret_cast<const wchar_t *>(text));
    return FAILED(status) ? status : copyPcm(pcm.Get(), samples, count);
}

void visor_speech_free(void *memory) { free(memory); }

int32_t visor_speech_has_recognizer() {
    const Apartment com;
    return com.ready() && chooseToken(SPCAT_RECOGNIZERS, nullptr).match;
}

visor_speech_input *visor_speech_create_input() { return new (std::nothrow) visor_speech_input; }

int32_t visor_speech_write(visor_speech_input *input, const int16_t *samples, size_t count) {
    std::lock_guard lock(input->mutex);
    if (input->stopped || input->finishedAt || !count) return 1;
    const size_t bytes = count * sizeof(int16_t);
    const size_t available = maxPcmBytes - std::min(maxPcmBytes, input->queue.size());
    // An oversized client buffer may occupy the queue on its own; never acknowledge audio we discarded.
    if (!input->queue.empty() && bytes > available) return 0;
    const auto *begin = reinterpret_cast<const uint8_t *>(samples);
    input->queue.insert(input->queue.end(), begin, begin + bytes);
    input->signal.notify_one();
    return 1;
}

void visor_speech_finish(visor_speech_input *input) {
    std::lock_guard lock(input->mutex);
    if (!input->finishedAt) input->finishedAt = GetTickCount64();
    input->signal.notify_all();
}

void visor_speech_stop(visor_speech_input *input) {
    std::lock_guard lock(input->mutex);
    input->stopped = true;
    input->signal.notify_all();
}

void visor_speech_destroy(visor_speech_input *input) { input->Release(); }

int32_t visor_speech_recognize(visor_speech_input *input, const uint16_t *language, int32_t partials,
                               visor_speech_report report, void *context) {
    const Apartment com;
    if (!com.ready()) return com.status;
    ComPtr<ISpRecognizer> recognizer;
    ComPtr<ISpRecoContext> sapi;
    ComPtr<ISpRecoGrammar> grammar;
    if (input->stopped) return 0;
    HRESULT status = bindRecognitionInput(input, reinterpret_cast<const wchar_t *>(language), recognizer);
    if (SUCCEEDED(status)) status = startDictation(recognizer.Get(), partials != 0, sapi, grammar);
    if (SUCCEEDED(status)) {
        while (!input->stopped) {
            if (input->writable.exchange(false)) report(context, visor_speech_writable, nullptr, 0);
            if (!receiveEvents(sapi.Get(), report, context)) break;
            const auto finished = input->finishedAt.load();
            if (finished && GetTickCount64() - finished > 10000) {
                status = HRESULT_FROM_WIN32(ERROR_TIMEOUT);
                break;
            }
            WaitForSingleObject(sapi->GetNotifyEventHandle(), 20);
        }
    }
    visor_speech_stop(input);
    if (SUCCEEDED(status)) recognizer->SetRecoState(SPRST_INACTIVE_WITH_PURGE);
    return status;
}
#endif
