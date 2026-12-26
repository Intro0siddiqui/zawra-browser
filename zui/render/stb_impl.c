#define STB_TRUETYPE_IMPLEMENTATION
#include "stb_truetype.h"

#include <stddef.h>
#include <stdint.h>

typedef struct ZuiStbGlyphMetrics {
    uint32_t width;
    uint32_t height;
    float bearing_x;
    float bearing_y;
    float advance;
} ZuiStbGlyphMetrics;

int zui_stb_font_info_size(void) {
    return (int)sizeof(stbtt_fontinfo);
}

int zui_stb_init_font(void *font_buf, size_t font_buf_size, const unsigned char *ttf_data, int ttf_len) {
    if (!font_buf || font_buf_size < sizeof(stbtt_fontinfo) || !ttf_data || ttf_len <= 0) {
        return 0;
    }
    int offset = stbtt_GetFontOffsetForIndex(ttf_data, 0);
    if (offset < 0) {
        return 0;
    }
    return stbtt_InitFont((stbtt_fontinfo *)font_buf, ttf_data, offset);
}

int zui_stb_rasterize_glyph(
    const void *font_buf,
    uint32_t codepoint,
    uint16_t px_size,
    unsigned char *out_buf,
    uint32_t out_stride,
    uint32_t max_w,
    uint32_t max_h,
    ZuiStbGlyphMetrics *out_metrics
) {
    if (!font_buf || !out_buf || !out_metrics || px_size == 0) {
        return 0;
    }

    const stbtt_fontinfo *info = (const stbtt_fontinfo *)font_buf;
    int glyph_index = stbtt_FindGlyphIndex(info, (int)codepoint);
    if (glyph_index == 0) {
        return 0;
    }

    float scale = stbtt_ScaleForPixelHeight(info, (float)px_size);

    int advance_w = 0;
    int lsb = 0;
    stbtt_GetGlyphHMetrics(info, glyph_index, &advance_w, &lsb);

    int x0 = 0, y0 = 0, x1 = 0, y1 = 0;
    stbtt_GetGlyphBitmapBox(info, glyph_index, scale, scale, &x0, &y0, &x1, &y1);

    int gw = x1 - x0;
    int gh = y1 - y0;

    if (gw <= 0 || gh <= 0) {
        out_metrics->width = 0;
        out_metrics->height = 0;
        out_metrics->bearing_x = (float)lsb * scale;
        out_metrics->bearing_y = 0.0f;
        out_metrics->advance = (float)advance_w * scale;
        return 1;
    }

    if ((uint32_t)gw > max_w || (uint32_t)gh > max_h) {
        return 0;
    }

    stbtt_MakeGlyphBitmap(
        info,
        out_buf,
        gw,
        gh,
        (int)out_stride,
        scale,
        scale,
        glyph_index
    );

    out_metrics->width = (uint32_t)gw;
    out_metrics->height = (uint32_t)gh;
    out_metrics->bearing_x = (float)x0;
    out_metrics->bearing_y = (float)(-y0);
    out_metrics->advance = (float)advance_w * scale;
    return 1;
}
