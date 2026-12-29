#include "rt.h"
#include "pool.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

enum { InvalidConcurrency, LaunchFailed, ChildFailed };

typedef struct {
    FlGroup *group;
    Word callback;
    Word (*invoke)(Word, Word);
    int fallible, output_managed;
    Word *items;
    unsigned char *owned;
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
            // rt.h: invoke consumes both arguments. Only this runner touches
            // the slot until join, even if cancellation races the call.
            Word value = map->invoke(fl_copy(map->callback), map->items[i]);
            if (map->fallible) {
                Word result = value;
                if (fl_tag(result) == 1) {
                    if (map->owned) map->owned[i] = 0;
                    // DESIGN §17: only the winner retains the payload via
                    // fl_field (runtime.c). Losing errors die with the box.
                    if (!fl_group_cancelled(map->group) && !atomic_exchange(&map->failed, 1)) {
                        map->error = fl_field(result, 0);
                        fl_group_cancel(map->group);
                    }
                    fl_drop(result);
                    return;
                }
                value = fl_field(result, 0);
                fl_drop(result);
            }
            map->items[i] = value;
            if (map->owned) map->owned[i] = map->output_managed;
        }
    }
}

Word fl_task_map_run(Word items, Word callback, Word limit, Word (*invoke)(Word, Word),
                     Word fallible, Word input_managed, Word output_managed, Word error_managed) {
    Map map = {.callback = callback, .invoke = invoke, .fallible = fallible,
               .output_managed = output_managed};
    Word failure = LaunchFailed, detail = limit;
    if (limit <= 0) {
        failure = InvalidConcurrency;
        goto fail;
    }

    // DESIGN §§17–18: traverse once. fl_field gives each slot its own
    // reference, even when another caller still owns the original list.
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
        // pool.h: join can skip queued runners. Track ownership per slot,
        // not per claim. Scalar maps need only the in-place word buffer.
        if (input_managed || output_managed) {
            map.owned = malloc(map.count);
            if (!map.owned) goto fail;
            memset(map.owned, input_managed, map.count);
        }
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
        items = fl_make(1, 2, 2 | output_managed, (Word[]){map.items[--map.count], items});
    free(map.owned);
    free(map.items);
    fl_drop(callback);
    return fl_make(0, 1, 1, &items);

fail:
    // Before the ownership buffer exists, all extracted slots are inputs.
    if (map.owned || input_managed)
        for (size_t i = 0; i < map.count; i++)
            if (!map.owned || map.owned[i]) fl_drop(map.items[i]);
    free(map.owned);
    free(map.items);
    fl_drop(items);
    fl_drop(callback);
    Word error = fl_make(failure, failure != LaunchFailed, failure == ChildFailed && error_managed, &detail);
    return fl_make(1, 1, 1, &error);
}
