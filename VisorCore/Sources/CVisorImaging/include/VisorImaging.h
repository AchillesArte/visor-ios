#ifndef VISOR_IMAGING_H
#define VISOR_IMAGING_H

#include <stdint.h>
#include <wchar.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const wchar_t *path;
    const char *value;
} VisorExifText;

int32_t visor_decode_image(const wchar_t *file, uint32_t *width, uint32_t *height, uint32_t **pixels);
int32_t visor_encode_jpeg(const wchar_t *file, uint32_t width, uint32_t height,
                         const uint32_t *pixels, float quality, const wchar_t *source,
                         const VisorExifText *tags, uint32_t tagCount);
void visor_image_free(void *allocation);

typedef struct VisorMP4 VisorMP4;
int32_t visor_mp4_open(const wchar_t *file, uint32_t width, uint32_t height,
                       const uint8_t *config, uint32_t configSize, uint32_t audioRate, uint32_t audioChannels,
                       const uint8_t *asc, uint32_t ascSize, VisorMP4 **writer);
int32_t visor_mp4_sample(VisorMP4 *writer, uint32_t audio, const uint8_t *bytes, uint32_t size,
                         int64_t ptsUs, int64_t durationUs, uint32_t key);
int32_t visor_mp4_finish(VisorMP4 *writer);
void visor_mp4_close(VisorMP4 *writer);

typedef struct VisorClip VisorClip;
int32_t visor_clip_open(const wchar_t *file, uint32_t decode, VisorClip **reader);
int32_t visor_clip_next(VisorClip *reader, int64_t *ptsUs, uint32_t *width,
                        uint32_t *height, uint32_t **pixels, uint32_t *end);
void visor_clip_close(VisorClip *reader);

#ifdef __cplusplus
}
#endif

#endif
