#include "Vorbis.h"
#include <stdlib.h>
#include <string.h>

#define STB_VORBIS_NO_STDIO
#define STB_VORBIS_NO_PUSHDATA_API
#include "build/stb_vorbis.c"

static void write32(uint8_t *field, uint32_t value) {
    for (int i = 0; i < 4; ++i) field[i] = (uint8_t)(value >> (8 * i));
}

uint8_t *ADOKTLDecodeVorbis(const uint8_t *input, int length, int *outputLength) {
    *outputLength = 0;
    stb_vorbis *stream = stb_vorbis_open_memory(input, length, NULL, NULL);
    if (!stream) return NULL;
    stb_vorbis_info info = stb_vorbis_get_info(stream);
    unsigned frames = stb_vorbis_stream_length_in_samples(stream);
    uint8_t *wav = NULL;
    if (info.channels < 1 || info.channels > 2 || !frames || !info.sample_rate ||
        info.sample_rate > 192000 || frames > (128u << 20) / 4) goto done;

    wav = malloc(44 + frames * 4);
    if (!wav) goto done;
    unsigned decoded = 0;
    while (decoded < frames) {
        int count = stb_vorbis_get_samples_short_interleaved(stream, 2,
            (short *)(wav + 44 + decoded * 4), (int)((frames - decoded) * 2));
        if (count <= 0) break;
        decoded += count;
    }
    if (!decoded) {
        free(wav);
        wav = NULL;
        goto done;
    }
    memcpy(wav, "RIFF", 4);
    write32(wav + 4, decoded * 4 + 36);
    memcpy(wav + 8, "WAVEfmt ", 8);
    write32(wav + 16, 16);
    write32(wav + 20, 1 | (2 << 16));
    write32(wav + 24, info.sample_rate);
    write32(wav + 28, info.sample_rate * 4);
    write32(wav + 32, 4 | (16 << 16));
    memcpy(wav + 36, "data", 4);
    write32(wav + 40, decoded * 4);
    *outputLength = (int)(44 + decoded * 4);
done:
    stb_vorbis_close(stream);
    return wav;
}
