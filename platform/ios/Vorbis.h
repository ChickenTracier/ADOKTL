#pragma once

#include <stdint.h>

// Returns a malloc-owned stereo PCM WAV, or NULL on unsupported streams.
uint8_t *ADOKTLDecodeVorbis(const uint8_t *input, int length, int *outputLength);
