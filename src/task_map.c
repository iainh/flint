#include "rt.h"
#include "pool.h"
#include <stdatomic.h>
#include <stdlib.h>

extern Word fl_invoke_map(Word callback, Word item);
extern Word fl_invoke_try_map(Word callback, Word item);

enum { InvalidConcurrency, LaunchFailed, ChildFailed };

typedef struct {
    FlGroup *group;
    Word callback;
    int fallible;
    Word *items;
    size_t count, runners;
    atomic_size_t next;
    atomic_int failed;
    Word error;
} Map;

static void run(void *ctx) {
    Map *map = ctx;
    for (;;) {
        // DESIGN §18: shrink claims near the tail to balance uneven CPU work.
        size_t start = atomic_load(&map->next);
        if (start >= map->count) return;
        size_t chunk = (map->count - start) / map->runners / 2;
        if (!chunk) chunk = 1;
        if (chunk > 1024) chunk = 1024;
        if (!atomic_compare_exchange_weak(&map->next, &start, start + chunk)) continue;

        for (size_t i = start; i < start + chunk; i++) {
            // A claim reserves storage, not admission. Keep the runner slot
            // through callback cleanup and disposal of the Result wrapper.
            if (fl_group_cancelled(map->group) || atomic_load(&map->failed)) return;
            Word callback = fl_copy(map->callback);
            if (!map->fallible) {
                map->items[i] = fl_invoke_map(callback, map->items[i]);
                continue;
            }
            Word result = fl_invoke_try_map(callback, map->items[i]);
            Word value = fl_field(result, 0);
            if (fl_tag(result) == 1) {
                // DESIGN §17: the first observed failure wins. Only its
                // runner writes error, and the parent reads it after join.
                if (!fl_group_cancelled(map->group) && !atomic_exchange(&map->failed, 1)) {
                    map->error = value;
                    fl_group_cancel(map->group);
                }
                fl_drop(result);
                return;
            }
            fl_drop(result);
            map->items[i] = value;
        }
    }
}

static Word map_limit(Word items, Word callback, Word limit, int fallible) {
    Map map = {.callback = callback, .fallible = fallible};
    Word failure = LaunchFailed, detail = limit;
    if (limit <= 0) {
        failure = InvalidConcurrency;
        goto fail;
    }

    // DESIGN §§17–18: traverse once. Each runner replaces its own Ints
    // in place, so completion order never changes the returned list.
    size_t capacity = 0;
    while (fl_tag(items) == 1) {
        if (map.count == capacity) {
            if (capacity > SIZE_MAX / sizeof(Word) / 2) goto fail;
            capacity = capacity ? 2 * capacity : 16;
            Word *grown = realloc(map.items, capacity * sizeof(Word));
            if (!grown) goto fail;
            map.items = grown;
        }
        map.items[map.count++] = fl_field(items, 0);
        Word tail = fl_field(items, 1);
        fl_drop(items);
        items = tail;
    }
    if (map.count) {
        map.group = fl_group_new();
        if (!map.group) goto fail;
        map.runners = fl_workers();
        if (map.runners > (size_t)limit) map.runners = limit;
        if (map.runners > map.count) map.runners = map.count;
        for (size_t i = 0; i < map.runners; i++) {
            if (!fl_group_start(map.group, run, &map)) break;
        }
        if (!fl_group_join(map.group)) {
            if (atomic_load(&map.failed)) {
                failure = ChildFailed;
                detail = map.error;
            }
            goto fail;
        }
    }
    while (map.count)
        items = fl_make(1, 2, 2, (Word[]){map.items[--map.count], items});
    free(map.items);
    fl_drop(callback);
    return fl_make(0, 1, 1, &items);

fail:
    free(map.items);
    fl_drop(items);
    fl_drop(callback);
    Word error = fl_make(failure, failure != LaunchFailed, 0, &detail);
    return fl_make(1, 1, 1, &error);
}

Word fl_task_map_limit(Word items, Word callback, Word limit) {
    return map_limit(items, callback, limit, 0);
}

Word fl_task_try_map_limit(Word items, Word callback, Word limit) {
    return map_limit(items, callback, limit, 1);
}

Word fl_task_map(Word items, Word callback) {
    return map_limit(items, callback, fl_workers(), 0);
}

Word fl_task_try_map(Word items, Word callback) {
    return map_limit(items, callback, fl_workers(), 1);
}
