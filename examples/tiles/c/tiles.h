// Scalar raylib bridge for `import c/tiles`. Every prototype uses only
// _Bool, fixed-width integers and void. Keep the window and its frame loop
// on the native main thread.
#ifndef FLINT_TILES_H
#define FLINT_TILES_H

#include <stdint.h>

// Open the 800x720 editor window. False without a display or a window.
_Bool tiles_open(void);

// Poll once per frame: close (-3), undo (-2), idle (-1), or the row-major
// index 0 to 47 of a clicked tile in the 8x6 grid.
int64_t tiles_poll(void);

// Draw one frame. Bit i of mask paints tile i blue; bits 48 and up are
// ignored. depth is the undo depth shown in the header.
void tiles_draw(int64_t mask, int64_t depth);

// Close the window if tiles_open created one. Safe after a failed open.
void tiles_close(void);

#endif
