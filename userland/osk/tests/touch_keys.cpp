// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host tests for where the touch keyboard's keys are and what fingers on them send.
#include "../TouchLayout.h"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <set>
#include <vector>

enum : unsigned { kA = 0x04, kB = 0x05, kShift = 0xe1, kRightShift = 0xe5, kOption = 0xe2, kCommand = 0xe3 };

static unsigned keyOf(unsigned usage) {
    for (unsigned key = 0; key < kTouchKeyCount; ++key)
        if (kTouchKeys[key].usage == usage) return key;
    assert(!"no such key");
    return 0;
}

static void testLayout() {
    float quarters[kTouchRows] = {};
    unsigned row = 0;
    std::set<unsigned> usages;
    for (const TouchKey &key : kTouchKeys) {
        assert(key.row == row || key.row == row + 1);  // touch_rect takes a row's keys to be neighbours in the table
        row = key.row;
        quarters[row] += key.quarters;
        assert(usages.insert(key.usage).second);
        assert((key.name == nullptr) == (key.mac != kTouchNoCode));
    }
    for (float sum : quarters) assert(sum == kTouchRowQuarters);

    const auto docked = touch_board(kFull, kLetters, false, 1600, 500);
    const TouchRect space = touch_rect(keyOf(kTouchSpace), 1600, 500);
    assert(space.x == 375 && space.w == 625);
    assert(touch_pick(&docked, 50, 450) == keyOf(kTouchGlobe));
    assert(touch_pick(&docked, 1590, 250) == keyOf(0x28));
    assert(touch_pick(&docked, 1350, 350) == keyOf(kTouchUp));
    assert(touch_pick(&docked, 1350, 450) == keyOf(0x51));

    const float screens[][2] = {{1696, 1200}, {1200, 1696}, {3392, 2400}, {2400, 3392}, {1132, 800}, {800, 1132}};
    for (const auto &screen : screens) {
        const float w = screen[0], h = touch_height(w, screen[1]);
        assert(h > 0 && h <= screen[1] * 0.4f);
        // In portrait there is room for square keys.
        if (w < screen[1]) assert(std::fabs(h / kTouchRows - w * 4 / kTouchRowQuarters) < 0.01f);
        const auto physical = touch_board(kFull, kLetters, true, w, h);
        double area = 0;
        for (unsigned a = 0; a < kTouchKeyCount; ++a) {
            const TouchRect r = touch_rect(a, w, h);
            assert(r.x >= 0 && r.y >= 0 && r.x + r.w <= w + 0.01f && r.y + r.h <= h + 0.01f);
            area += double(r.w) * r.h;
            assert(touch_pick(&physical, r.x + r.w / 2, r.y + r.h / 2) == a);
            for (unsigned b = 0; b < a; ++b) {
                const TouchRect o = touch_rect(b, w, h);
                assert(r.x + 0.01f >= o.x + o.w || o.x + 0.01f >= r.x + r.w || r.y + 0.01f >= o.y + o.h || o.y + 0.01f >= r.y + r.h);
            }
        }
        // As much as the keyboard and no overlap: no gap either.
        assert(std::fabs(area / (double(w) * h) - 1) < 1e-4);
        assert(touch_pick(&physical, -1, h / 2) == kTouchKeyCount && touch_pick(&physical, w / 2, h) == kTouchKeyCount);
    }
}

// The input bits the descriptor declares, and a usage in them at the place the report has it.
static void testDescriptor() {
    unsigned size = 0, count = 0, input = 0, output = 0;
    for (unsigned i = 0; i < sizeof(kTouchDescriptor);) {
        const uint8_t item = kTouchDescriptor[i], length = item & 3;
        const uint8_t value = length ? kTouchDescriptor[i + 1] : 0;
        if ((item & 0xfc) == 0x74) size = value;
        if ((item & 0xfc) == 0x94) count = value;
        if ((item & 0xfc) == 0x80) input += size * count;
        if ((item & 0xfc) == 0x90) output += size * count;
        i += 1 + length;
    }
    assert(input == 8 * sizeof(TouchReport) && sizeof(TouchReport) == 13 && output == 8);
    for (const TouchKey &key : kTouchKeys)
        assert(key.usage < 8 * sizeof(TouchReport::keys) || (key.usage >= kTouchModifiers && key.usage < kTouchModifiers + 8) ||
               key.usage >= kTouchGlobe);
}

// Fingers on the keys, and the reports they sent.
struct Hands {
    TouchState state = {};
    std::vector<TouchReport> sent;

    void take(TouchReports out) {
        assert(out.count <= 3);
        for (unsigned i = 0; i < out.count; ++i) {
            // A modifier and a key never change together: which came first would be the system's guess.
            const TouchReport before = sent.empty() ? TouchReport{} : sent.back(), &after = out.report[i];
            const bool keys = memcmp(before.keys, after.keys, sizeof(after.keys)) || before.fn != after.fn;
            assert(keys != (before.modifiers != after.modifiers));
            sent.push_back(after);
        }
        assert(sent.empty() || !memcmp(&sent.back(), &state.now, sizeof(state.now)));
    }
    void down(unsigned usage) { take(touch_down(&state, keyOf(usage))); }
    void up(unsigned usage, bool tapped = true) { take(touch_up(&state, keyOf(usage), tapped)); }
    void tap(unsigned usage) { down(usage), up(usage); }
    bool has(unsigned usage) const {
        const TouchReport &r = state.now;
        return usage >= kTouchModifiers ? r.modifiers >> (usage - kTouchModifiers) & 1 : r.keys[usage / 8] >> usage % 8 & 1;
    }
    bool idle() const { return !state.now.modifiers && !state.now.fn && !memcmp(state.now.keys, TouchReport{}.keys, 11); }
};

static void testKeys() {
    Hands h;
    // The second key goes down before the first lifts, as in fast typing.
    h.down(kA), h.down(kB);
    assert(h.has(kA) && h.has(kB));
    h.up(kA);
    assert(!h.has(kA) && h.has(kB));
    h.up(kB);
    assert(h.idle() && h.sent.size() == 4);

    // A second finger on a key that is down types it again, and the key is up when both have lifted.
    h.sent.clear();
    h.down(kA), h.down(kA);
    assert(h.sent.size() == 3 && h.has(kA));
    h.up(kA);
    assert(h.has(kA));
    h.up(kA);
    assert(h.idle());

    h.down(kTouchGlobe);
    assert(h.state.now.fn == 1);
    h.up(kTouchGlobe);
    assert(h.idle());
}

static void testTappedModifiers() {
    Hands h;
    // For one key, up to its lift.
    h.tap(kShift);
    assert(h.has(kShift));
    h.down(kA);
    assert(h.has(kShift));
    h.up(kA);
    assert(h.idle());

    // The next key goes down first: without the shift.
    h.tap(kShift), h.down(kA), h.down(kB);
    assert(!h.has(kShift) && h.has(kA) && h.has(kB));
    h.up(kA), h.up(kB);
    assert(h.idle());

    // Two of them for the same key.
    h.tap(kCommand), h.tap(kShift);
    assert(h.has(kCommand) && h.has(kShift));
    h.tap(kA);
    assert(h.idle());

    // Tapped again: not for the next key.
    h.tap(kShift), h.tap(kShift);
    assert(h.idle());
    // A tapped one that is then held belongs to the finger.
    h.tap(kShift), h.down(kShift), h.tap(kA), h.tap(kB);
    assert(h.has(kShift));
    h.up(kShift);
    assert(h.idle());

    // The Globe key and caps lock are not the next key.
    h.tap(kShift), h.tap(kTouchGlobe), h.tap(kTouchCapsLock);
    assert(h.has(kShift));
    h.tap(kA);
    assert(h.idle());
}

static void testHeldModifiers() {
    Hands h;
    h.down(kShift), h.tap(kA), h.tap(kB);
    assert(h.has(kShift));
    h.up(kShift);  // short, but a key went down with it
    assert(h.idle());

    h.down(kShift), h.up(kShift, false);
    assert(h.idle());

    // Each shift is its own.
    h.down(kShift), h.down(kRightShift), h.up(kShift, false);
    assert(!h.has(kShift) && h.has(kRightShift));
    h.up(kRightShift, false);
    assert(h.idle());

    // One held, one tapped: the tapped one goes with the key, the held one stays.
    h.down(kOption), h.tap(kShift), h.tap(kA);
    assert(h.has(kOption) && !h.has(kShift));
    h.up(kOption);
    assert(h.idle());
}

static void testRelease() {
    Hands h;
    h.down(kShift), h.down(kA);
    const TouchReport none = {};
    TouchReports out = touch_release(&h.state);
    assert(out.count == 1 && !memcmp(&out.report[0], &none, sizeof(none)) && h.idle());
    // Nothing more to say, also when the fingers that were on the keys lift.
    assert(touch_release(&h.state).count == 0);
    assert(touch_up(&h.state, keyOf(kA), true).count == 0 && touch_up(&h.state, keyOf(kShift), true).count == 0 && h.idle());
}

static void testBoards() {
    TouchState held = {};
    for (unsigned code : std::vector<unsigned>{keyOf(kTouchHide), kSplit, kMerge, kFloat, kDrag, kPage, kMore, kSmaller, kLarger}) {
        assert(touch_down(&held, code).count == 0);
        assert(touch_up(&held, code, true).count == 0);
    }
    for (const auto &screen : std::vector<std::pair<float, float>>{{1696,1200}, {800,1132}, {1132,800}, {2400,3392}}) {
        const auto [w, h] = screen;
        const TouchRect l = touch_panel(kLeftHalf, w, h, 1), r = touch_panel(kRightHalf, w, h, 1);
        assert(l.x == 0 && l.w < r.x && r.x + r.w == w && r.h == l.h);
        for (float z : {.8f, 1.f, 1.6f}) {
            const TouchRect f = touch_panel(kFloating, w, h, z);
            assert(f.w > 0 && f.h > 0 && f.w < w && f.h < h);
            for (auto page : {kLetters, kNumbers, kSymbols}) {
                std::set<unsigned> letters;
                unsigned spaces = 0;
                for (auto type : {kLeftHalf, kRightHalf, kFloating}) {
                    const TouchRect p = touch_panel(type, w, h, z);
                    const TouchBoard b = touch_board(type, page, false, p.w, p.h);
                    std::set<unsigned> local;
                    for (unsigned i = 0; i < b.count; ++i) {
                        const TouchSlot &slot = b.slots[i];
                        const TouchRect a = slot.r;
                        assert(a.x >= 0 && a.y >= 0 && a.w > 0 && a.h > 0);
                        assert(a.x + a.w <= p.w + .01f && a.y + a.h <= p.h + .01f);
                        assert(touch_pick(&b, a.x + a.w/2, a.y + a.h/2) == slot.code);
                        for (unsigned j = 0; j < i; ++j) {
                            const auto o = b.slots[j].r;
                            assert(a.x + .01f >= o.x + o.w || o.x + .01f >= a.x + a.w ||
                                   a.y + .01f >= o.y + o.h || o.y + .01f >= a.y + a.h);
                        }
                        const unsigned k = slot.code & ~kShifted;
                        assert(k != kNone && k <= kLarger);
                        local.insert(slot.code);
                        if (k >= kNone) continue;
                        unsigned usage = kTouchKeys[k].usage;
                        if (usage == kTouchSpace) ++spaces;
                        if (usage < 4 || usage > 29) continue;
                        assert(page == kLetters);
                        if (type != kFloating) {
                            assert(letters.insert(usage).second);
                            assert((type == kLeftHalf) == !!strchr("qwertasdfgzxcv", 'a' + usage - 4));
                        }
                    }
                    assert(local.count(kDrag) && local.count(kPage));
                    if (type != kLeftHalf) assert(local.count(kMerge) && local.count(keyOf(kTouchHide)));
                    if (type == kFloating && page == kLetters)
                        for (unsigned usage = 4; usage <= 29; ++usage) assert(local.count(keyOf(usage)));
                    if (page != kLetters) assert(local.count(kMore));
                }
                assert(spaces == 3 && letters.size() == (page == kLetters ? 26 : 0));
            }
        }
    }
    const auto b = touch_board(kFull, kLetters, false, 1600, 500);
    assert(touch_pick(&b, 1450, 350) == kSplit && touch_pick(&b, 1550, 350) == kFloat);
    assert(touch_pick(&b, 1550, 299) == keyOf(0x28));
    const auto shift = touch_board(kFull, kLetters, true, 1600, 500);
    assert(touch_pick(&shift, 1450, 350) == keyOf(0x4b) && touch_pick(&shift, 1550, 350) == keyOf(0x4e));
    assert(touch_position('?') == (kShifted | keyOf(0x38)));
    assert(touch_position('!') == (kShifted | keyOf(0x1e)));
    assert(touch_position('{') == (kShifted | keyOf(0x2f)));
}

static void testSplitZoom() {
    for (const auto &screen : std::vector<std::pair<float, float>>{{1696,1200}, {800,1132}, {1132,800}, {1033,941}, {2400,3392}}) {
        const auto [w, h] = screen;
        TouchRect previous = {};
        for (int step = 8; step <= 16; ++step) {
            const float z = step / 10.f;
            const auto l = touch_panel(kLeftHalf, w, h, z), r = touch_panel(kRightHalf, w, h, z);
            assert(l.x == 0 && r.x + r.w == w && l.h == r.h && r.h < h);
            assert(r.x - l.w >= l.w / 5);
            assert(l.w >= previous.w && l.h >= previous.h);
            if (step <= 12 || w == 1696) assert(l.w > previous.w && l.h > previous.h);
            if (w == 1696) assert(l.w == roundf(1696 * .255f * z) && l.h == roundf(394 * z));
            previous = l;
            for (auto page : {kLetters, kNumbers, kSymbols}) {
                const auto left = touch_board(kLeftHalf, page, false, l.w, l.h);
                const float bar = left.slots[0].r.h;
                assert(touch_pick(&left, l.w * .09f, bar/2) == keyOf(0x50));
                assert(touch_pick(&left, l.w * .27f, bar/2) == keyOf(kTouchRight));
                assert(touch_pick(&left, l.w * .5f, bar/2) == kDrag);
                assert(touch_pick(&left, l.w * .73f, bar/2) == kSmaller);
                assert(touch_pick(&left, l.w * .91f, bar/2) == kLarger);
                for (unsigned i = 0; i < left.count; ++i)
                    if (left.slots[i].code == kDrag) assert(left.slots[i].r.w >= bar * 1.5f);
            }
        }
    }
}

int main() {
    testSplitZoom();
    testBoards();
    testLayout();
    testDescriptor();
    testKeys();
    testTappedModifiers();
    testHeldModifiers();
    testRelease();
    std::puts("touch keys PASS");
    return 0;
}
