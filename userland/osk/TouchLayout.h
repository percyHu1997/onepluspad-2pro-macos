// SPDX-License-Identifier: BSD-2-Clause-Patent
// Key codes below kTouchKeyCount index the HID table. Controls never reach the report builder.
#pragma once
#include "TouchKeys.h"
#include <math.h>

typedef enum { kFull, kLeftHalf, kRightHalf, kFloating } TouchLayout;
typedef enum { kLetters, kNumbers, kSymbols } TouchPage;
enum {
    kNone = kTouchKeyCount, kSplit, kFloat, kMerge, kPage, kMore, kDrag, kSmaller, kLarger,
    kShifted = 0x100
};

typedef struct {
    unsigned code;
    TouchRect r;
    char hint;
} TouchSlot;

typedef struct {
    TouchSlot slots[kTouchKeyCount];
    unsigned count;
} TouchBoard;

static inline unsigned touch_index(unsigned usage) {
    for (unsigned k = 0; k < kTouchKeyCount; ++k)
        if (kTouchKeys[k].usage == usage) return k;
    return kNone;
}

// ANSI positions, not text to insert. The input source supplies the actual legends and characters.
static inline unsigned touch_position(char c) {
    const char *plain = "abcdefghijklmnopqrstuvwxyz1234567890-=\\[];'\x60,./";
    const char *upper = "!@#$%^&*()_+|{}:\"~<>?";
    if (!c) return kNone;
    const char *p = strchr(upper, c);
    if (p) return kShifted | touch_position(plain[26 + (p - upper)]);
    p = strchr(plain, c);
    if (!p) return kNone;
    const unsigned i = (unsigned)(p - plain);
    // The bracket pair precedes backslash on the HID page, followed by Non-US #.
    static const uint8_t punctuation[] = {0x2d, 0x2e, 0x31, 0x2f, 0x30, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38};
    return touch_index(i < 36 ? 4 + i : punctuation[i - 36]);
}

static inline void touch_add(TouchBoard *b, unsigned code, float x, float y, float w, float h, char hint) {
    const TouchSlot slot = {code, {x, y, w, h}, hint};
    b->slots[b->count++] = slot;
}

static inline unsigned touch_pick(const TouchBoard *b, float x, float y) {
    for (unsigned i = 0; i < b->count; ++i) {
        const TouchRect r = b->slots[i].r;
        if (x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h) return b->slots[i].code;
    }
    return kNone;
}

static inline void touch_letters(TouchBoard *b, const char *line, unsigned start, unsigned n,
                                 float x, float y, float w, float h, bool hints) {
    for (unsigned i = 0; i < n; ++i)
        touch_add(b, touch_position(line[start + i]), x + i * w / n, y, w / n, h, hints ? "1234567890"[start + i] : 0);
}

// The thumb layout spans 25.5% of the 1696 x 1200 design on the left and 5% more on the right.
static const float kRightScale = 1.05f;
static inline float touch_half_width(float w, float h) {
    return fminf(w, h) * (1696 * 0.255f / 1200);
}

// Same tenths as the floating controls. Leave one of the five left-hand columns clear between panels.
static inline int touch_split_limit(float w, float h) {
    for (int step = 16; step > 8; --step) {
        const float width = touch_half_width(w, h) * (step / 10.f);
        const float left = roundf(width);
        if (w - roundf(width * kRightScale) - left >= left / 5) return step;
    }
    return 8;
}

static inline TouchRect touch_panel(TouchLayout layout, float w, float h, float zoom) {
    float x = 0, width = w, height = touch_height(w, h);
    if (layout == kFloating) {
        const float scale = zoom * fminf(w, h) / 1200;
        width = roundf(604 * scale);
        height = roundf(353 * scale);
        x = w - width;
    } else if (layout != kFull) {
        const float scale = fminf(zoom, touch_split_limit(w, h) / 10.f);
        width = roundf(touch_half_width(w, h) * scale * (layout == kRightHalf ? kRightScale : 1));
        height = roundf(394 * fminf(w, h) / 1200 * scale);
        if (layout == kRightHalf) x = w - width;
    }
    const TouchRect r = {x, 0, width, height};
    return r;
}

static inline TouchBoard touch_board(TouchLayout layout, TouchPage page, bool shift, float w, float h) {
    TouchBoard b = {{{0, {0, 0, 0, 0}, 0}}, 0};
    if (layout == kFull) {
        for (unsigned key = 0; key < kTouchKeyCount; ++key) {
            unsigned code = key;
            if (!shift && kTouchKeys[key].usage == 0x4b) code = kSplit;
            if (!shift && kTouchKeys[key].usage == 0x4e) code = kFloat;
            const TouchSlot slot = {code, touch_rect(key, w, h), 0};
            b.slots[b.count++] = slot;
        }
        return b;
    }

    static const char *const rows[][3] = {
        {"qwertyuiop", "asdfghjkl", "zxcvbnm"},
        {"1234567890", "-/:;()$&@", ".,?!'\"+"},
        {"[]{}#%^*+=", "_\\|~<>$&@", "\x60;:!?/-"},
    };
    const char *const *lines = rows[page];
    const bool abc = page == kLetters;
    const unsigned left = abc ? touch_index(0xe1) : (unsigned)kMore;
    const unsigned right = abc ? touch_index(0xe5) : (unsigned)kMore;
    const unsigned globe = touch_index(kTouchGlobe), space = touch_index(kTouchSpace), hide = touch_index(kTouchHide);
    const unsigned back = touch_index(0x2a), enter = touch_index(0x28);
    const bool floating = layout == kFloating;
    const float scale = h / (floating ? 353 : 394);
    const float bar = (floating ? 67 : 70) * scale, pad = (floating ? 9 : 7) * scale;
    const float u = (h - bar - 12 * scale) / 4, y = bar + 2 * u, bottom = y + u, a = w - 2 * pad;
    if (floating) {
        touch_add(&b, kSmaller, 0, 0, 84*scale, bar, 0);
        touch_add(&b, kLarger, 84*scale, 0, 84*scale, bar, 0);
        touch_add(&b, kDrag, 168*scale, 0, w - 364*scale, bar, 0);
        touch_add(&b, kMerge, w - 196*scale, 0, 98*scale, bar, 0);
        touch_add(&b, kSplit, w - 98*scale, 0, 98*scale, bar, 0);
        touch_letters(&b, lines[0], 0, 10, pad, bar, a, u, abc);
        touch_letters(&b, lines[1], 0, 9, pad + a*.05f, bar+u, a*.9f, u, false);
        const float side = a / 7;
        touch_add(&b, left, pad, y, side, u, 0);
        touch_letters(&b, lines[2], 0, 7, pad+side, y, a-2*side, u, false);
        touch_add(&b, back, pad+a-side, y, side, u, 0);
        const float unit = a / 10;
        touch_add(&b, kPage, pad, bottom, unit*1.5f, u, 0);
        touch_add(&b, globe, pad+unit*1.5f, bottom, unit, u, 0);
        touch_add(&b, touch_position(','), pad+unit*2.5f, bottom, unit, u, 0);
        touch_add(&b, space, pad+unit*3.5f, bottom, unit*3.1f, u, 0);
        touch_add(&b, touch_position('.'), pad+unit*6.6f, bottom, unit, u, 0);
        touch_add(&b, enter, pad+unit*7.6f, bottom, unit*1.4f, u, 0);
        touch_add(&b, hide, pad+unit*9, bottom, unit, u, 0);
    } else if (layout == kLeftHalf) {
        const float span = a*.865f, unit = a/5.75f;
        touch_add(&b, touch_index(0x50), 0, 0, w*.18f, bar, 0);
        touch_add(&b, touch_index(kTouchRight), w*.18f, 0, w*.18f, bar, 0);
        touch_add(&b, kDrag, w*.36f, 0, w*.28f, bar, 0);
        touch_add(&b, kSmaller, w*.64f, 0, w*.18f, bar, 0);
        touch_add(&b, kLarger, w*.82f, 0, w*.18f, bar, 0);
        touch_letters(&b, lines[0], 0, 5, pad, bar, span, u, abc);
        touch_letters(&b, lines[1], 0, 5, pad+a*.071f, bar+u, span, u, false);
        touch_add(&b, left, pad, y, span/5, u, 0);
        touch_letters(&b, lines[2], 0, 4, pad+span/5, y, span*4/5, u, false);
        touch_add(&b, kPage, pad, bottom, unit*1.3f, u, 0);
        touch_add(&b, globe, pad+unit*1.3f, bottom, unit, u, 0);
        touch_add(&b, space, pad+unit*2.3f, bottom, unit*3.45f, u, 0);
    } else {
        const float unit = a/5.8f, mid = a*.92f;
        touch_add(&b, kDrag, 0, 0, w*.52f, bar, 0);
        touch_add(&b, kMerge, w*.52f, 0, w*.24f, bar, 0);
        touch_add(&b, kFloat, w*.76f, 0, w*.24f, bar, 0);
        touch_letters(&b, lines[0], 5, 5, pad, bar, a*5/6, u, abc);
        touch_add(&b, back, pad+a*5/6, bar, a/6, u, 0);
        touch_letters(&b, lines[1], 5, 4, pad+a-mid, bar+u, mid*4/5.5f, u, false);
        touch_add(&b, enter, pad+a-mid*1.5f/5.5f, bar+u, mid*1.5f/5.5f, u, 0);
        touch_letters(&b, lines[2], 4, 3, pad, y, a/2, u, false);
        touch_add(&b, touch_position(abc ? ',' : ':'), pad+a/2, y, a/6, u, 0);
        touch_add(&b, touch_position(abc ? '.' : ';'), pad+a*4/6, y, a/6, u, 0);
        touch_add(&b, right, pad+a*5/6, y, a/6, u, 0);
        touch_add(&b, space, pad, bottom, unit*3.3f, u, 0);
        touch_add(&b, kPage, pad+unit*3.3f, bottom, unit*1.5f, u, 0);
        touch_add(&b, hide, pad+a-unit, bottom, unit, u, 0);
    }
    return b;
}
