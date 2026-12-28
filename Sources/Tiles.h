#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// 5K BGRA. Each row mask uses its low 40 bits, one per 128x64 tile.
enum {
  DSSTileWidth = 128,
  DSSTileHeight = 64,
  DSSColumns = 40,
  DSSRows = 45,
  DSSHeaderBytes = 4,
  DSSRowCapacity = DSSColumns * (8 + DSSTileWidth * DSSTileHeight * 4),
  DSSPacketLimit = DSSHeaderBytes + DSSRows * DSSRowCapacity
};

typedef struct {
  const void *pixels;
  size_t pitch;
} DSSImage;

typedef struct DSSTiles DSSTiles;
DSSTiles *DSSCreateTiles(bool residuals);
void DSSFreeTiles(DSSTiles *tiles);

// Synchronous. Input images are borrowed, remain immutable and are not
// retained. The encoder owns the output until the next call.
size_t DSSEncode(DSSTiles *tiles, DSSImage image, DSSImage previous,
                 const uint64_t dirty[DSSRows], const void **output);

// Decode into a different, tightly packed screen. 'stale' names the tiles on
// which this destination differs from previous. 'changed' is the new delta.
bool DSSDecode(const void *packet, size_t count, void *output,
               const void *previous, const uint64_t stale[DSSRows],
               uint64_t changed[DSSRows], bool residuals);
