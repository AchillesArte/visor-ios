#ifndef CVISOR_SPEECH_H
#define CVISOR_SPEECH_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// All strings are UTF-16 with a terminal zero. Returned PCM uses malloc.
int32_t visor_speech_has_voice(void);
int32_t visor_speech_voice_support(const uint16_t *language);
int32_t visor_speech_synthesize(const uint16_t *language, const uint16_t *text,
                               int16_t **samples, size_t *count);
void visor_speech_free(void *memory);

enum visor_speech_event {
    visor_speech_begin = 1,
    visor_speech_partial = 2,
    visor_speech_segment = 3,
    visor_speech_writable = 4,
};

typedef void (*visor_speech_report)(void *context, int32_t event,
                                    const uint16_t *text, float confidence);
typedef struct visor_speech_input visor_speech_input;

int32_t visor_speech_has_recognizer(void);
visor_speech_input *visor_speech_create_input(void);
// Returns 0 on a full queue. Returns 1 for consumed input after stop or failure.
int32_t visor_speech_write(visor_speech_input *input, const int16_t *samples, size_t count);
void visor_speech_finish(visor_speech_input *input);
void visor_speech_stop(visor_speech_input *input);
void visor_speech_destroy(visor_speech_input *input);
// Synchronously consumes the input on a background COM thread. Return -1 if the language is unavailable.
int32_t visor_speech_recognize(visor_speech_input *input, const uint16_t *language, int32_t partials,
                               visor_speech_report report, void *context);

#ifdef __cplusplus
}
#endif
#endif
