#include "rt.h"
#include <raylib.h>
#include <stdlib.h>

enum { Columns = 8, Rows = 6, Size = 80, Stride = 88 };

static Rectangle tile(int i) {
    return (Rectangle){ 52 + i % Columns * Stride, 116 + i / Columns * Stride, Size, Size };
}

static int hovered(void) {
    Vector2 mouse = GetMousePosition();
    for (int i = 0; i < Columns * Rows; i++) {
        if (CheckCollisionPointRec(mouse, tile(i))) return i;
    }
    return -1;
}

Word fl_ray_open(void) {
#ifdef __linux__
    // raylib 5.5 src/rcore.c: InitWindow starts GL even if InitPlatform fails.
    // An empty variable names no display, just like an unset one.
    const char *x11 = getenv("DISPLAY"), *wayland = getenv("WAYLAND_DISPLAY");
    if ((!x11 || !*x11) && (!wayland || !*wayland)) return 0;
#endif
    SetTraceLogLevel(LOG_WARNING);
    SetConfigFlags(FLAG_MSAA_4X_HINT);
    InitWindow(800, 720, "Flint | Tile editor");
    if (!IsWindowReady()) return 0;
    SetTargetFPS(60);
    return 1;
}

Word fl_ray_poll(void) {
    // EndDrawing polls events for the next frame (raylib 5.5 src/rcore.c).
    if (WindowShouldClose()) return -3;
    if (IsKeyPressed(KEY_U)) return -2;
    return IsMouseButtonPressed(MOUSE_BUTTON_LEFT) ? hovered() : -1;
}

Word fl_ray_draw(Word pixels, Word depth) {
    const Color ink = { 20, 29, 46, 255 }, panel = { 47, 61, 83, 255 };
    const Color paper = { 246, 245, 238, 255 }, muted = { 188, 204, 227, 255 };
    const Color blue = { 44, 119, 252, 255 }, accent = { 99, 221, 255, 255 };
    int hover = hovered();
    BeginDrawing();
    ClearBackground(ink);

    DrawRectangle(52, 34, 16, 16, accent);
    DrawRectangle(72, 34, 16, 16, blue);
    DrawRectangle(52, 54, 16, 16, blue);
    DrawRectangle(72, 54, 16, 16, paper);
    DrawText("Tile editor", 108, 32, 40, paper);
    const char *history = TextFormat("Undo depth: %lld", (long long)depth);
    DrawText(history, 748 - MeasureText(history, 20), 42, 20, accent);

    DrawRectangleRounded((Rectangle){ 40, 104, 720, 544 }, 0.07f, 8, panel);
    Word len;
    const Word *data = fl_array_data(pixels, &len);
    for (int i = 0; i < Columns * Rows; i++) {
        Rectangle box = tile(i);
        DrawRectangleRounded(box, 0.2f, 8, i < len && data[i] == 1 ? blue : paper);
        if (i == hover) DrawRectangleRoundedLinesEx(box, 0.2f, 8, 3, accent);
    }
    fl_drop(pixels);

    DrawRectangleRounded((Rectangle){ 52, 671, 20, 20 }, 0.4f, 6, blue);
    DrawText("Click a tile to paint", 84, 671, 20, muted);
    DrawRectangleRounded((Rectangle){ 654, 665, 32, 32 }, 0.3f, 6, panel);
    DrawText("U", 664, 671, 20, paper);
    DrawText("Undo", 698, 671, 20, muted);
    EndDrawing();
    return 0;
}

Word fl_ray_close(void) {
    // fl_ray_open can fail before or inside InitWindow. Close only a window.
    if (IsWindowReady()) CloseWindow();
    return 0;
}
