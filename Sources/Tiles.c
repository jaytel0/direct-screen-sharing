#include "Tiles.h"
#include <arm_neon.h>
#include <compression.h>
#include <dispatch/dispatch.h>
#include <stdlib.h>
#include <string.h>

enum {
  W = DSSTileWidth,
  H = DSSTileHeight,
  Columns = DSSColumns,
  Rows = DSSRows,
  Width = W * Columns,
  Height = H * Rows,
  Pitch = Width * 4,
  TileBytes = W * H * 4,
  Residual = 0x8000,
  Solid = 0xffff,
  RGB = 0x8000
};

static const uint64_t columnMask = (1ULL << Columns) - 1;

// Wire format on Apple silicon (little endian). A motion vector followed by
// strictly increasing tile IDs. Rectangles are relative to the tile. Size zero
// copies the shifted rectangle from the previous *complete* frame. A solid
// carries one BGRA value. Values above 0x8000 flag packed opaque colors.
// Otherwise the bytes are raw or a smaller LZ4 block. In TIL2 only, bit
// 15 of the index denotes a full tile of LZ4-compressed XOR differences
// from the shifted reference. The size field is then a plain byte count.
typedef struct {
  int16_t dx, dy;
} Motion;
typedef struct {
  uint16_t index, size;
  uint8_t x, y, w, h;
} Record;
_Static_assert(sizeof(Record) == 8 && sizeof(Motion) == DSSHeaderBytes,
               "Wire layout");
_Static_assert(Columns *Rows < Residual, "Tile indices reserve the high bit");
_Static_assert(Rows <= 64 && Columns < 64, "Tile masks fit in 64 bits");
_Static_assert(TileBytes == RGB, "A full raw tile fits below packed colors");

static inline const uint8_t *at(DSSImage image, int x, int y) {
  return (const uint8_t *)image.pixels + y * image.pitch + x * 4;
}
static inline bool inside(int x, int y, int w, int h) {
  return x >= 0 && x + w <= Width && y >= 0 && y + h <= Height;
}
static bool equalRect(const uint8_t *a, size_t sa, const uint8_t *b, size_t sb,
                      int w, int h) {
  for (int i = 0; i < h; ++i)
    if (memcmp(a + i * sa, b + i * sb, w * 4))
      return false;
  return true;
}
static void copyRect(uint8_t *dst, size_t ds, const uint8_t *src, size_t ss,
                     int w, int h) {
  for (int i = 0; i < h; ++i)
    memcpy(dst + i * ds, src + i * ss, w * 4);
}

// Index a few horizontal lines of the reference and probe along perpendicular
// lines in the new frame. A large moving window intersects both sets of lines,
// even when it travels hundreds of pixels diagonally between two captures.
// The hash is only a search accelerator. All copied rectangles are verified.
enum {
  Entries = 32768,
  SampleLimit = 96,
  CandidateLimit = 64,
  // The widest comparison starts at x + 207 and spans 24 pixels.
  LandmarkWidth = 232,
  LandmarkHeight = 209,
  SearchPasses = 8,
  WideSearchMinimum = 24
};

// Flat two-color patterns can match at dozens of offsets. Avoid accepting
// one as the motion of the entire desktop before inspecting textured areas.
static bool textured(const uint8_t *p) {
  uint32_t first, second;
  memcpy(&first, p, 4);
  second = first;
  for (int i = 1; i < 16; ++i) {
    uint32_t v;
    memcpy(&v, p + 4 * i, 4);
    if (v != first) {
      if (second != first && second != v)
        return true;
      second = v;
    }
  }
  return false;
}

// A four-pixel hash loses smooth fills and repeated gradients. Distant
// samples in both directions make offsets distinctive on those surfaces.
static inline unsigned landmark(const uint8_t *p, size_t pitch) {
  uint32_t a, b, c, d;
  memcpy(&a, p, 4);
  memcpy(&b, p + 207 * 4 + pitch * 8, 4);
  memcpy(&c, p + 59 * 4 + pitch * 208, 4);
  memcpy(&d, p + 143 * 4 + pitch * 119, 4);
  uint8x16_t q = vreinterpretq_u8_u32((uint32x4_t){a, b, c, d});
  uint8x16_t first = vreinterpretq_u8_u32(vdupq_n_u32(a));
  if (vmaxvq_u8(vabdq_u8(q, first)) < 12)
    return 0;
  uint32_t h =
      a * 0x9e3779b1u ^ b * 0x85ebca77u ^ c * 0xc2b2ae3du ^ d * 0x27d4eb2fu;
  return (h ^ (h >> 16)) & (Entries - 1);
}

// Score candidate offsets on changed regions spread across the screen.
// A repeating gradient can have the same 32-by-4 pattern at many offsets.
typedef struct {
  struct {
    int x, y;
  } samples[SampleLimit];
  Motion tried[CandidateLimit], best;
  int count, checked, score;
} Votes;

// Allow two changed pixels per group of 16 during the search. A successful
// estimate alone can never authorize a copy. NEON represents true as -1.
static inline bool alike(const uint8_t *a, const uint8_t *b) {
  uint32x4_t count = vdupq_n_u32(0);
  for (int i = 0; i < 64; i += 16)
    count = vsubq_u32(count, vceqq_u32(vreinterpretq_u32_u8(vld1q_u8(a + i)),
                                       vreinterpretq_u32_u8(vld1q_u8(b + i))));
  return vaddvq_u32(count) >= 14;
}

// Stop when a candidate covers almost all sampled changes or the search
// budget is exhausted. The encoder still verifies every reused pixel.
static bool consider(Votes *v, DSSImage now, DSSImage old, Motion m) {
  if ((!m.dx && !m.dy) || !v->count)
    return false;
  for (int i = 0; i < v->checked; i++)
    if (v->tried[i].dx == m.dx && v->tried[i].dy == m.dy)
      return false;
  if (v->checked >= CandidateLimit)
    return true;
  v->tried[v->checked++] = m;
  int score = 0;
  for (int i = 0; i < v->count; i++) {
    int x = v->samples[i].x, y = v->samples[i].y;
    if (inside(x + m.dx, y + m.dy, 32, 4) &&
        alike(at(now, x, y), at(old, x + m.dx, y + m.dy)) &&
        alike(at(now, x, y + 3), at(old, x + m.dx, y + 3 + m.dy)))
      score++;
  }
  if (score > v->score) {
    v->score = score;
    v->best = m;
  }
  return score * 100 >= v->count * 85;
}

// Use a small local marker before trying the much wider landmarks. The
// red and green channels are sufficient for a first pass, and ignoring the
// bottom two bits makes the search less sensitive to dither.
static inline uint32_t marker(const uint8_t *p) {
  uint32_t a, b, c;
  memcpy(&a, p, 4);
  memcpy(&b, p + 20, 4);
  memcpy(&c, p + 44, 4);
  a &= 0x00fcfc00;
  b &= 0x00fcfc00;
  c &= 0x00fcfc00;
  if (a == b && b == c)
    return 0;
  uint32_t hash = a * 0x85ebca77u ^ b * 0xc2b2ae3du ^ c * 0x27d4eb2fu;
  return (hash ^ (hash >> 16)) & (Entries - 1);
}
static bool sparseTranslation(Votes *v, DSSImage now, DSSImage old,
                              const uint64_t *dirty, int *table) {
  memset(table, 0, Entries * sizeof(*table));
  for (int y = 79; y < Height - 4; y += 211) {
    for (uint64_t bits = dirty[y / H] & columnMask; bits; bits &= bits - 1) {
      int l = __builtin_ctzll(bits) * W;
      const uint8_t *p = at(old, l, y);
      for (int x = 0; x < W - 16; ++x) {
        unsigned k = marker(p + x * 4);
        // A repeated marker or a hash collision is ambiguous.
        if (k)
          table[k] = table[k] ? -1 : y * Width + l + x;
      }
    }
  }
  for (int x = 231; x <= Width - 128; x += 281) {
    for (int row = 0; row < Rows; row++) {
      if (!(dirty[row] & (1ULL << (x / W))))
        continue;
      for (int j = 0; j < H - 4; j++) {
        int y = row * H + j;
        const uint8_t *p = at(now, x, y);
        unsigned k = marker(p);
        if (!k)
          continue;
        int idx = table[k];
        if (idx <= 0)
          continue;
        int xx = idx % Width, yy = idx / Width;
        if ((xx == x && yy == y) || !inside(xx, yy, 128, 78) ||
            y + 77 >= Height || !alike(p, at(old, xx, yy)) ||
            !alike(at(now, x + 16, y + 3), at(old, xx + 16, yy + 3)) ||
            !alike(at(now, x + 111, y + 77), at(old, xx + 111, yy + 77)) ||
            !memcmp(p, at(old, x, y), 64))
          continue;
        // A diagonal gradient can look identical one pixel away. Leave
        // those offsets to the wider landmark search.
        if (alike(p, at(now, x - 1, y + 1)) || alike(p, at(now, x + 1, y + 1)))
          continue;
        if (v->checked >= 16)
          return false;
        if (consider(v, now, old, (Motion){xx - x, yy - y}))
          return true;
      }
    }
  }
  return false;
}

// Ignore slight color variations on flat surfaces when scoring movement.
static inline bool contrast(const uint8_t *p) {
  uint8x16x4_t pixels = vld4q_u8(p);
  for (int c = 0; c < 3; c++) {
    if (vmaxvq_u8(pixels.val[c]) - vminvq_u8(pixels.val[c]) >= 12)
      return true;
  }
  return false;
}

// A coprime stride visits the whole grid before repeating.
static inline int sampleTile(int i) { return (i * 487 + 939) % (Rows * Columns); }

static Motion translation(DSSImage now, DSSImage old, const uint64_t *dirty,
                          int area, int *table, Motion hint) {
  Motion none = {0};
  if (!old.pixels || area < 8)
    return none;

  // Each 32x4 sample fits inside its tile, including the last row and column.
  Votes votes = {0};
  int examined = 0;
  for (int i = 0; i < Rows * Columns && votes.count < SampleLimit; ++i) {
    int id = sampleTile(i);
    int col = id % Columns, row = id / Columns;
    if (!(dirty[row] & (1ULL << col)))
      continue;
    examined++;
    int x = col * W + 17 + (row * 37 + col * 11) % 64,
        y = row * H + 12 + (row * 29 + col * 17) % 38;
    if (!memcmp(at(now, x, y), at(old, x, y), 128) || !contrast(at(now, x, y)))
      continue;
    votes.samples[votes.count].x = x;
    votes.samples[votes.count++].y = y;
  }
  if (!votes.count)
    return none;
  if (consider(&votes, now, old, hint))
    return votes.best;
  // Check vertical scrolling and short drags first.
  int probes = 0;
  for (int i = 0; i < votes.count && probes < 8; i++) {
    int x = votes.samples[i].x, y = votes.samples[i].y;
    const uint8_t *p = at(now, x, y);
    if (!textured(p) || !memcmp(p, at(old, x, y), 32))
      continue;
    // After the first local probe, search a sparse grid. Preserve the
    // original vote budget for ambiguous text and repeated gradients.
    if (probes == 1 && votes.count >= 12) {
      Votes fast = votes;
      if (sparseTranslation(&fast, now, old, dirty, table))
        return fast.best;
      // Keep a weaker estimate only as a fallback for the wider search.
      if (!votes.score)
        votes.best = fast.best;
    }
    probes++;
    for (int d = 1; d <= 320; ++d) {
      if (y >= d &&
          equalRect(p, now.pitch, at(old, x, y - d), old.pitch, 32, 4)) {
        if (consider(&votes, now, old, (Motion){0, -d}))
          return votes.best;
        goto next;
      }
      if (y + d <= Height - 4 &&
          equalRect(p, now.pitch, at(old, x, y + d), old.pitch, 32, 4)) {
        if (consider(&votes, now, old, (Motion){0, d}))
          return votes.best;
        goto next;
      }
    }
    // Common drag distances. This also catches text with repetitive
    // four-pixel fingerprints that would evict one another in the index.
    for (int step = 0; step <= 96; ++step) {
      int yy = y + ((step & 1) ? -(step + 1) / 2 : step / 2);
      if (yy < 0 || yy > Height - 4)
        continue;
      for (int xx = x < 64 ? 0 : x - 64; xx <= x + 64 && xx <= Width - 32;
           ++xx) {
        const uint8_t *q = at(old, xx, yy);
        if (!memcmp(p, q, 16) && equalRect(p, now.pitch, q, old.pitch, 32, 4)) {
          if (consider(&votes, now, old, (Motion){xx - x, yy - y}))
            return votes.best;
          goto next;
        }
      }
    }
  next:;
  }

  // A scene cut or a video can change almost every sample. Small static
  // borders used to force the full landmark sweep even when all eight
  // probes failed. Keep searching for any motion hint or sparse pattern.
  const bool noMatch = votes.count == SampleLimit && !votes.score &&
                       !votes.best.dx && !votes.best.dy;
  if (area < WideSearchMinimum ||
      (noMatch && examined <= SampleLimit * 5 / 4 && probes == 8))
    return votes.best;
  memset(table, 0, Entries * sizeof(*table));
  for (int y = 81; y <= Height - LandmarkHeight; y += 157) {
    if (!dirty[y / H])
      continue;
    const uint8_t *p = at(old, 0, y);
    for (int x = 0; x <= Width - LandmarkWidth; ++x) {
      unsigned key = landmark(p + x * 4, old.pitch);
      if (key)
        table[key] = y * Width + x;
    }
  }
  // Search every eighth line first. Each pass spans the whole desktop,
  // so a repeated pattern near the top cannot consume the entire search.
  for (int pass = 0; pass < SearchPasses; pass++) {
    for (int y = pass; y <= Height - LandmarkHeight; y += SearchPasses) {
      if (!dirty[y / H])
        continue;
      for (int x = 93; x <= Width - LandmarkWidth; x += 153) {
        if (!(dirty[y / H] & (1ULL << (x / W))))
          continue;
        const uint8_t *p = at(now, x, y);
        if (!memcmp(p, at(old, x, y), 32) || !contrast(p))
          continue;
        const int index = table[landmark(p, now.pitch)];
        if (!index)
          continue;
        int xx = index % Width, yy = index / Width;
        if ((x == xx && y == yy) ||
            !equalRect(p, now.pitch, at(old, xx, yy), old.pitch, 32, 4) ||
            memcmp(p + 207 * 4 + now.pitch * 8, at(old, xx + 207, yy + 8),
                   96) ||
            memcmp(p + 59 * 4 + now.pitch * 208, at(old, xx + 59, yy + 208),
                   64) ||
            memcmp(p + 143 * 4 + now.pitch * 119, at(old, xx + 143, yy + 119),
                   64))
          continue;
        if (consider(&votes, now, old, (Motion){xx - x, yy - y}))
          return votes.best;
      }
    }
    // After probing two lines out of eight across the whole desktop, stop
    // searching dense animations if even these wide landmarks found no
    // motion. Copies are still verified exactly by the encoder below.
    if (votes.score * 20 > votes.count * 13 ||
        (pass == 1 && noMatch && !votes.score))
      break;
  }
  return votes.best;
}

// Lossless 16-pixel groups for opaque, high-detail imagery. Each of G, B-G,
// R-G is represented by a constant, a base plus 4-bit offsets, or 16 bytes.
// The color transform wraps in both directions. It never rounds or subsamples.
static inline unsigned writeChannel(uint8_t **p, uint8x16_t v) {
  uint8_t min = vminvq_u8(v), max = vmaxvq_u8(v);
  if (max == min) {
    *(*p)++ = min;
    return 0;
  }
  if (max - min < 16) {
    *(*p)++ = min;
    uint8x16_t residual = vsubq_u8(v, vdupq_n_u8(min));
    vst1_u8(*p, vorr_u8(vget_low_u8(residual),
                        vshl_n_u8(vget_high_u8(residual), 4)));
    *p += 8;
    return 1;
  }
  vst1q_u8(*p, v);
  *p += 16;
  return 2;
}

static size_t packRGB(uint8_t *out, const uint8_t *src, size_t size) {
  if (size < 1024 || size % 64)
    return 0;
  // LZ4 is much better on text or flat fills. Probe across the tile.
  int repeats = 0;
  for (size_t i = 0; i < 32; ++i) {
    const uint8_t *a = src + ((i * (size / 4 - 1)) / 32) * 4;
    repeats += !memcmp(a, a + 4, 4);
  }
  if (repeats > 9)
    return 0;
  uint8_t *p = out;
  uint8x16_t bias = vdupq_n_u8(128);
  uint8x16_t alpha = vdupq_n_u8(255);
  for (size_t i = 0; i < size; i += 64) {
    uint8x16x4_t bgra = vld4q_u8(src + i);
    alpha = vandq_u8(alpha, bgra.val[3]);
    uint8x16_t base = vsubq_u8(bgra.val[1], bias);
    uint8_t *tag = p++;
    unsigned g = writeChannel(&p, bgra.val[1]);
    unsigned b = writeChannel(&p, vsubq_u8(bgra.val[0], base));
    unsigned r = writeChannel(&p, vsubq_u8(bgra.val[2], base));
    *tag = g | (b << 2) | (r << 4);
  }
  return vminvq_u8(alpha) == 255 ? p - out : 0;
}

static inline bool readChannel(const uint8_t **p, const uint8_t *end,
                               unsigned type, uint8x16_t *v) {
  if (type == 0) {
    if (*p == end)
      return false;
    *v = vdupq_n_u8(*(*p)++);
  } else if (type == 1) {
    if (end - *p < 9)
      return false;
    uint8x16_t min = vdupq_n_u8(*(*p)++);
    uint8x8_t offsets = vld1_u8(*p);
    *p += 8;
    *v = vaddq_u8(min, vcombine_u8(vand_u8(offsets, vdup_n_u8(15)),
                                   vshr_n_u8(offsets, 4)));
  } else if (type == 2) {
    if (end - *p < 16)
      return false;
    *v = vld1q_u8(*p);
    *p += 16;
  } else
    return false;
  return true;
}

static bool unpackRGB(uint8_t *out, size_t bytes, const uint8_t *p,
                      size_t length) {
  const uint8_t *end = p + length;
  if (bytes % 64)
    return false;
  for (size_t i = 0; i < bytes; i += 64) {
    if (p == end)
      return false;
    unsigned tag = *p++;
    uint8x16_t g, b, r;
    if (!readChannel(&p, end, tag & 3, &g) ||
        !readChannel(&p, end, (tag >> 2) & 3, &b) ||
        !readChannel(&p, end, tag >> 4, &r))
      return false;
    uint8x16_t base = vsubq_u8(g, vdupq_n_u8(128));
    uint8x16x4_t bgra = {
        {vaddq_u8(b, base), g, vaddq_u8(r, base), vdupq_n_u8(255)}};
    vst4q_u8(out + i, bgra);
  }
  return p == end;
}

typedef struct {
  size_t size;
  uint8_t *scratch;
  uint8_t packed[TileBytes];
  uint8_t delta[TileBytes];
  uint8_t data[DSSRowCapacity];
} Lane;

struct DSSTiles {
  DSSImage image, previous;
  const uint64_t *dirty;
  uint64_t changed[Rows];
  uint8_t firstLine[Rows][Columns];
  Motion shift;
  bool predict;
  int table[Entries];
  Lane lanes[Rows];
  uint8_t packet[DSSPacketLimit];
};
DSSTiles *DSSCreateTiles(bool residuals) {
  DSSTiles *t = calloc(1, sizeof(DSSTiles));
  if (!t)
    return NULL;
  size_t size = compression_encode_scratch_buffer_size(COMPRESSION_LZ4_RAW);
  for (int i = 0; i < Rows; ++i) {
    t->lanes[i].scratch = malloc(size);
    if (!t->lanes[i].scratch) {
      DSSFreeTiles(t);
      return NULL;
    }
  }
  t->predict = residuals;
  return t;
}
void DSSFreeTiles(DSSTiles *t) {
  if (!t)
    return;
  for (int i = 0; i < Rows; ++i)
    free(t->lanes[i].scratch);
  free(t);
}

// Trim matching rows and columns. Most caret changes fit in a few hundred
// bytes. This also isolates the moving part of a tile at the edge of a window.
static bool trim(Record *r, const uint8_t *a, size_t sa, const uint8_t *b,
                 size_t sb, int y) {
  int bottom = H, left = W, right = 0;
  while (y < H && !memcmp(a + y * sa, b + y * sb, W * 4))
    y++;
  if (y == H)
    return false;
  while (bottom > y + 1 &&
         !memcmp(a + (bottom - 1) * sa, b + (bottom - 1) * sb, W * 4))
    bottom--;
  for (int i = y; i < bottom && (left || right < W); ++i) {
    const uint8_t *s = a + i * sa, *d = b + i * sb;
    for (int x = 0; x < left; x++) {
      if (memcmp(s + x * 4, d + x * 4, 4)) {
        left = x;
        break;
      }
    }
    for (int x = W; x > right; x--) {
      if (memcmp(s + (x - 1) * 4, d + (x - 1) * 4, 4)) {
        right = x;
        break;
      }
    }
  }
  r->x = left;
  r->y = y;
  r->w = right - left;
  r->h = bottom - y;
  return true;
}

// Try a compact lossless residual on shifted tiles with small edits.
// The samples only select a coding. All bytes are always reconstructed.
static size_t prediction(Lane *lane, uint8_t *out, const uint8_t *src,
                         size_t stride, const uint8_t *base, size_t pitch) {
  // A vertical scroll can leave most of a tile similar but reveal an
  // expensive new strip along one edge. Check both ends before encoding.
  const size_t middle = (W - 16) / 2 * 4;
  if (!alike(src + middle, base + middle) ||
      !alike(src + (H - 1) * stride + middle, base + (H - 1) * pitch + middle))
    return 0;
  for (int y = 0; y < H; y++) {
    for (int x = 0; x < W * 4; x += 16) {
      const uint8x16_t v = veorq_u8(vld1q_u8(src + y * stride + x),
                                    vld1q_u8(base + y * pitch + x));
      vst1q_u8(lane->delta + y * W * 4 + x, v);
    }
  }
  return compression_encode_buffer(out, TileBytes / 4, lane->delta, TileBytes,
                                   lane->scratch, COMPRESSION_LZ4_RAW);
}

// Reported damage is often a whole window or the whole screen for one caret.
// Keep only the tiles whose pixels differ, so the motion search and the
// encoder both see the real change. Read each line once, in memory order.
static void compareRow(void *context, size_t row) {
  DSSTiles *t = context;
  DSSImage now = t->image, old = t->previous;
  const uint64_t dirty = t->dirty[row] & columnMask;
  uint64_t changed = 0;
  for (int j = 0; j < H && changed != dirty; ++j) {
    const uint8_t *a = at(now, 0, (int)row * H + j);
    const uint8_t *b = at(old, 0, (int)row * H + j);
    // Once a tile differs, skip it on all remaining scanlines. Rechecking
    // the whole width first would also reread the prefix on each mismatch.
    if (!changed && dirty == columnMask && !memcmp(a, b, Pitch))
      continue;
    for (uint64_t rest = dirty & ~changed; rest; rest &= rest - 1) {
      int col = __builtin_ctzll(rest);
      if (memcmp(a + col * W * 4, b + col * W * 4, W * 4)) {
        t->firstLine[row][col] = j;
        changed |= 1ULL << col;
      }
    }
  }
  t->changed[row] = changed;
}

static void encodeRow(void *context, size_t row) {
  DSSTiles *t = context;
  Lane *lane = &t->lanes[row];
  size_t size = 0;
  DSSImage now = t->image, old = t->previous;
  const int dx = t->shift.dx, dy = t->shift.dy;
  // The direct motion path skips compareRow. Discard unchanged bands in
  // one contiguous read before checking individual shifted tiles.
  if (old.pixels && t->dirty != t->changed && now.pitch == Pitch &&
      old.pitch == Pitch &&
      (t->dirty[row] & columnMask) == columnMask &&
      !memcmp(at(now, 0, row * H), at(old, 0, row * H), Pitch * H)) {
    lane->size = 0;
    return;
  }
  for (int col = 0; col < Columns; ++col) {
    if (old.pixels && !(t->dirty[row] & (1ULL << col)))
      continue;
    const int ox = col * W, oy = (int)row * H;
    int x = ox, y = oy;
    Record record = {row * Columns + col, 0, 0, 0, W, H};
    const uint8_t *src = at(now, x, y);
    if (old.pixels) {
      // Promote a fully shifted tile to one copy. Adjacent copies can be
      // combined into long sequential reads on the viewer.
      if ((dx || dy) && inside(x + dx, y + dy, W, H) &&
          equalRect(src, now.pitch, at(old, x + dx, y + dy), old.pitch, W, H)) {
        memcpy(lane->data + size, &record, sizeof(record));
        size += sizeof(record);
        continue;
      }
      // The preliminary scan has already proved the preceding lines equal.
      int first = t->dirty == t->changed ? t->firstLine[row][col] : 0;
      if (!trim(&record, src, now.pitch, at(old, x, y), old.pitch, first))
        continue;
      x += record.x;
      y += record.y;
      src = at(now, x, y);
      if ((dx || dy) && inside(x + dx, y + dy, record.w, record.h) &&
          equalRect(src, now.pitch, at(old, x + dx, y + dy), old.pitch,
                    record.w, record.h)) {
        memcpy(lane->data + size, &record, sizeof(record));
        size += sizeof(record);
        continue;
      }
    }
    const size_t bytes = record.w * record.h * 4;
    uint8_t *out = lane->data + size + sizeof(record);
    copyRect(lane->packed, record.w * 4, src, now.pitch, record.w, record.h);
    size_t n;
    if (!memcmp(lane->packed, lane->packed + 4, bytes - 4)) {
      memcpy(out, lane->packed, 4);
      record.size = Solid;
      n = 4;
    } else if (t->predict && old.pixels && bytes >= TileBytes / 2 &&
               inside(ox + dx, oy + dy, W, H) &&
               (n = prediction(lane, out, at(now, ox, oy), now.pitch,
                               at(old, ox + dx, oy + dy), old.pitch))) {
      // The difference covers the entire tile even if trim removed an edge.
      record = (Record){record.index | Residual, n, 0, 0, W, H};
    } else if ((n = packRGB(out, lane->packed, bytes))) {
      record.size = RGB | n;
    } else {
      n = compression_encode_buffer(out, bytes - 1, lane->packed, bytes,
                                    lane->scratch, COMPRESSION_LZ4_RAW);
      if (!n) {
        memcpy(out, lane->packed, bytes);
        n = bytes;
      }
      record.size = n;
    }
    memcpy(lane->data + size, &record, sizeof(record));
    size += sizeof(record) + n;
  }
  lane->size = size;
}

// For a caret or small selection, dispatching 45 jobs costs more than
// doing the work on the capture or decode queue.
static void applyRows(uint64_t rows, void *context,
                      void (*work)(void *, size_t)) {
  if (__builtin_popcountll(rows) <= 2) {
    for (uint64_t mask = rows; mask; mask &= mask - 1)
      work(context, __builtin_ctzll(mask));
  } else {
    dispatch_apply_f(Rows, DISPATCH_APPLY_AUTO, context, work);
  }
}

typedef struct {
  uint64_t rows;
  int tiles;
} Damage;

static Damage damage(const uint64_t *masks) {
  Damage result = {0};
  for (int i = 0; i < Rows; i++) {
    uint64_t mask = masks[i] & columnMask;
    if (mask) {
      result.rows |= 1ULL << i;
      result.tiles += __builtin_popcountll(mask);
    }
  }
  return result;
}

// Sample at most 4 KiB per surface. During a drag or scroll, six changed
// samples are enough to try motion directly. After a pause require at least
// 80% of the grid samples to change, so a small video still gets a tighter
// search area. Both paths verify every copy against the actual pixels.
static bool widespreadChanges(DSSImage now, DSSImage old,
                              const uint64_t *dirty, Motion shift) {
  const int threshold = (shift.dx || shift.dy) ? 6 : 52;
  int changes = 0;
  for (int i = 0; i < 64; i++) {
    int id = sampleTile(i);
    int col = id % Columns, row = id / Columns;
    if (!(dirty[row] & (1ULL << col)))
      continue;
    int x = col * W + W / 2, y = row * H + H / 2;
    if (memcmp(at(now, x, y), at(old, x, y), 64) && ++changes >= threshold)
      return true;
  }
  return false;
}

size_t DSSEncode(DSSTiles *t, DSSImage image, DSSImage previous,
                 const uint64_t *dirty, const void **output) {
  if (!t || !dirty || !output || !image.pixels || image.pitch < Pitch ||
      (previous.pixels && previous.pitch < Pitch))
    return 0;
  t->image = image;
  t->previous = previous;
  t->dirty = dirty;
  Damage work = damage(dirty);
  // Precise damage below the wide search threshold is cheaper to trim once.
  if (previous.pixels && work.tiles >= WideSearchMinimum &&
      !widespreadChanges(image, previous, dirty, t->shift)) {
    memset(t->changed, 0, sizeof(t->changed));
    applyRows(work.rows, t, compareRow);
    t->dirty = t->changed;
    work = damage(t->changed);
  }
  uint64_t rows = previous.pixels ? work.rows : (1ULL << Rows) - 1;
  t->shift = translation(image, previous, t->dirty, work.tiles, t->table,
                         t->shift);
  memcpy(t->packet, &t->shift, sizeof(Motion));
  applyRows(rows, t, encodeRow);
  t->image = t->previous = (DSSImage){0};
  t->dirty = NULL;
  size_t bytes = sizeof(Motion);
  for (int i = 0; i < Rows; ++i) {
    if (!(rows & (1ULL << i)))
      continue;
    Lane *lane = &t->lanes[i];
    memcpy(t->packet + bytes, lane->data, lane->size);
    bytes += lane->size;
  }
  *output = t->packet;
  return bytes;
}

typedef struct {
  uint8_t *out;
  const uint8_t *previous;
  const uint64_t *stale;
  Motion shift;
  struct {
    const uint8_t *start;
    uint64_t changes;
    bool invalid;
  } rows[Rows];
} Decode;

static void decodeRow(void *context, size_t row) {
  Decode *d = context;
  uint64_t mask = d->rows[row].changes | d->stale[row];
  if (!mask)
    return;
  const uint8_t *p = d->rows[row].start;
  uint8_t scratch[TileBytes + 1];
  for (int col = 0; col < Columns; ++col) {
    uint64_t bit = 1ULL << col;
    if (!(mask & bit))
      continue;
    int x = col * W, y = (int)row * H;
    int start = y * Pitch + x * 4;
    Record r = {0};
    if (d->rows[row].changes & bit) {
      memcpy(&r, p, sizeof(Record));
      p += sizeof(Record);
    } else {
      // A 5K width sweep favored scanline copies from 12 KiB per line
      // and fixed-size tile copies for shorter spans. Mask off a new
      // slot's unused high bits and stop at any record, even a partial one.
      uint64_t staleOnly = d->stale[row] & ~d->rows[row].changes & columnMask;
      // Columns < 64 guarantees at least one set bit in this complement.
      int run = __builtin_ctzll(~(staleOnly >> col));
      if (run >= 24) {
        copyRect(d->out + start, Pitch, d->previous + start, Pitch, run * W, H);
        col += run - 1;
        continue;
      }
    }
    if ((d->stale[row] & bit) && (r.w < W || r.h < H))
      copyRect(d->out + start, Pitch, d->previous + start, Pitch, W, H);
    if (!r.w)
      continue;
    x += r.x;
    y += r.y;
    uint8_t *dst = d->out + y * Pitch + x * 4;
    int span = r.w;
    if (r.w == W && r.h == H && (!r.size || r.size == Solid)) {
      int step = r.size == Solid ? 4 : 0;
      while (col + 1 < Columns &&
             (d->rows[row].changes & (1ULL << (col + 1)))) {
        Record next;
        memcpy(&next, p + step, sizeof(Record));
        if (next.w != W || next.h != H || r.size != next.size ||
            (step && memcmp(p, p + step + sizeof(Record), 4)))
          break;
        ++col;
        span += W;
        p += step + sizeof(Record);
      }
    }
    if (!r.size) {
      copyRect(dst, Pitch,
               d->previous + (y + d->shift.dy) * Pitch + (x + d->shift.dx) * 4,
               Pitch, span, r.h);
    } else if (r.size == Solid) {
      for (int i = 0; i < r.h; ++i)
        memset_pattern4(dst + i * Pitch, p, span * 4);
      p += 4;
    } else {
      const size_t bytes = r.w * r.h * 4;
      const uint8_t *tile = p;
      if (r.size > RGB) {
        r.size -= RGB;
        if (!unpackRGB(scratch, bytes, p, r.size)) {
          d->rows[row].invalid = true;
          return;
        }
        tile = scratch;
      } else if (r.size < bytes) {
        if (compression_decode_buffer(scratch, bytes + 1, p, r.size, NULL,
                                      COMPRESSION_LZ4_RAW) != bytes) {
          d->rows[row].invalid = true;
          return;
        }
        tile = scratch;
      }
      if (r.index & Residual) {
        const uint8_t *from =
            d->previous + (y + d->shift.dy) * Pitch + (x + d->shift.dx) * 4;
        for (int j = 0; j < H; j++)
          for (int k = 0; k < W * 4; k += 16)
            vst1q_u8(dst + j * Pitch + k,
                     veorq_u8(vld1q_u8(from + j * Pitch + k),
                              vld1q_u8(tile + j * W * 4 + k)));
      } else {
        copyRect(dst, Pitch, tile, r.w * 4, r.w, r.h);
      }
      p += r.size;
    }
  }
}

bool DSSDecode(const void *packet, size_t count, void *output,
               const void *previous, const uint64_t *stale, uint64_t *changed,
               bool residuals) {
  if (!packet || !output || !stale || !changed || count < sizeof(Motion) ||
      count > DSSPacketLimit || output == previous)
    return false;
  Decode d = {.out = output, .previous = previous, .stale = stale};
  const uint8_t *p = packet, *end = p + count;
  memcpy(&d.shift, p, sizeof(Motion));
  p += sizeof(Motion);
  int last = -1;
  // Validate all coordinates and all record boundaries before parallel writes.
  while (p < end) {
    if (end - p < (ptrdiff_t)sizeof(Record))
      return false;
    Record r;
    memcpy(&r, p, sizeof(Record));
    const bool residual = (r.index & Residual) != 0;
    r.index &= ~Residual;
    const int row = r.index / Columns, col = r.index % Columns;
    if (residual && (!residuals || !previous || r.w != W || r.h != H ||
                     !r.size || r.size > TileBytes / 4 ||
                     !inside(col * W + d.shift.dx, row * H + d.shift.dy, W, H)))
      return false;
    if (r.index <= last || row >= Rows || !r.w || !r.h || r.x + r.w > W ||
        r.y + r.h > H)
      return false;
    if (!previous && (r.index != last + 1 || r.w != W || r.h != H || !r.size))
      return false;
    if (!r.size && !inside(col * W + r.x + d.shift.dx,
                           row * H + r.y + d.shift.dy, r.w, r.h))
      return false;
    const int bytes =
        r.size == Solid ? 4 : (r.size > RGB ? r.size - RGB : r.size);
    if (!d.rows[row].start)
      d.rows[row].start = p;
    p += sizeof(Record);
    if (bytes > r.w * r.h * 4 || bytes > end - p)
      return false;
    p += bytes;
    d.rows[row].changes |= 1ULL << col;
    last = r.index;
  }
  if (!previous && last != Rows * Columns - 1)
    return false;
  uint64_t rows = 0;
  for (int i = 0; i < Rows; i++)
    if ((d.rows[i].changes | stale[i]) & columnMask)
      rows |= 1ULL << i;
  applyRows(rows, &d, decodeRow);
  for (int i = 0; i < Rows; ++i) {
    if (d.rows[i].invalid)
      return false;
    changed[i] = d.rows[i].changes;
  }
  return true;
}
