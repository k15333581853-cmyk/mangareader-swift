#ifndef READER_JPEG_H
#define READER_JPEG_H
#include <stdint.h>
#include <stddef.h>
typedef int (*RJCancel)(void);
// Decode at 1:1. Copy a native region (step 1) or accumulate all samples
// into a smaller display surface, with no intermediate full-page bitmap.
int rj_render(const uint8_t *encoded, size_t size, int width, int height,
              int x, int y, int w, int h, int step, int rows,
              uint8_t *rgba, size_t capacity, RJCancel cancel);
#endif
