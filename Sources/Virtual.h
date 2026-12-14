#include "Tiles.h"
#import <CoreGraphics/CoreGraphics.h>
CGDirectDisplayID makeDisplay(unsigned int refreshRate, const CGSize *sizes, size_t count);

void releaseDisplay(void);
