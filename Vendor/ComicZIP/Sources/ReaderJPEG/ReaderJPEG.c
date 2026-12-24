#include "ReaderJPEG.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <setjmp.h>
#include "jpeglib.h"

typedef struct {
    struct jpeg_error_mgr error;
    jmp_buf escape;
    struct jpeg_decompress_struct decoder;
    uint8_t *band;
} ReaderSession;

static void fail(j_common_ptr info) {
    ReaderSession *s = (ReaderSession *)info->err;
    longjmp(s->escape, 1);
}

static int render(ReaderSession *s, const uint8_t *encoded, size_t size, int width,
                  int height, int x, int y, int w, int h, int step, int rows,
                  uint8_t *out, RJCancel cancel) {
    if (setjmp(s->escape)) return 0;
    j_decompress_ptr d = &s->decoder;
    d->err = jpeg_std_error(&s->error);
    d->err->error_exit = fail;
    jpeg_create_decompress(d);
    jpeg_mem_src(d, encoded, size);
    if (jpeg_read_header(d, TRUE) != JPEG_HEADER_OK ||
        d->image_width != (JDIMENSION)width || d->image_height != (JDIMENSION)height ||
        d->data_precision != 8 || (d->num_components != 1 && d->num_components != 3) ||
        jpeg_has_multiple_scans(d) || d->arith_code) return 0;
    d->out_color_space = JCS_EXT_RGBA;
    d->scale_num = d->scale_denom = 1;
    if (!jpeg_start_decompress(d) || d->output_components != 4 ||
        d->output_width != (JDIMENSION)width || d->output_height != (JDIMENSION)height) return 0;
    // Keep a halo above the requested rectangle for fancy chroma upsampling.
    int skip = y > 32 ? ((y - 32) / 16) * 16 : 0;
    if (skip && jpeg_skip_scanlines(d, skip) != (JDIMENSION)skip) return 0;
    size_t stride = (size_t)width * 4;
    rows -= rows % step;
    s->band = malloc(stride * rows);
    if (!s->band) return 0;
    JSAMPROW scan[128];
    for (int i=0; i<rows; ++i) scan[i] = s->band + stride*i;
    while (d->output_scanline < (JDIMENSION)y) {
        if (!jpeg_read_scanlines(d, scan, 1)) return 0;
    }
    for (int by=0; by<h; by+=rows) {
        if (cancel && cancel()) return 0;
        int n = h-by < rows ? h-by : rows;
        for (int done=0; done<n;) {
            int got = (int)jpeg_read_scanlines(d, scan+done, n-done);
            if (!got) return 0;
            done += got;
        }
        for (int j=0; j<n; j+=step) {
            if (step == 1) {
                memcpy(out, scan[j]+4*x, 4*w);
                out += 4*w;
                continue;
            }
            int dy = n-j < step ? n-j : step;
            for (int i=0; i<w; i+=step) {
                int dx = w-i < step ? w-i : step;
                unsigned r=0, g=0, b=0, count=dx*dy;
                for (int v=0; v<dy; ++v) {
                    const uint8_t *p = scan[j+v]+4*(x+i);
                    for (int u=0; u<dx; ++u, p+=4) { r+=p[0]; g+=p[1]; b+=p[2]; }
                }
                *out++ = (r+count/2)/count;
                *out++ = (g+count/2)/count;
                *out++ = (b+count/2)/count;
                *out++ = 255;
            }
        }
    }
    if (d->output_scanline == d->output_height && !jpeg_finish_decompress(d)) return 0;
    return d->err->num_warnings == 0;
}

int rj_render(const uint8_t *encoded, size_t size, int width, int height,
              int x, int y, int w, int h, int step, int rows,
              uint8_t *rgba, size_t capacity, RJCancel cancel) {
    if (!encoded || !rgba || !size || width<1 || height<1 || width>65535 || height>65535 ||
        x<0 || y<0 || w<1 || h<1 || w>width-x || h>height-y ||
        step<1 || step>16 || rows<step || rows>128 ||
        capacity < (size_t)((w+step-1)/step)*((h+step-1)/step)*4) return 0;
    ReaderSession *s = calloc(1,sizeof(*s));
    if (!s) return 0;
    int ok = render(s,encoded,size,width,height,x,y,w,h,step,rows,rgba,cancel);
    jpeg_destroy_decompress(&s->decoder);
    free(s->band);
    free(s);
    return ok;
}
