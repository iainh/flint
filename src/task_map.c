#include "rt.h"
#include "pool.h"
#include "task_failure.h"
#include <stdatomic.h>
#include <stdlib.h>

enum { MAP_OK, MAP_ERROR, MAP_ABNORMAL };
enum { UNSTARTED, ENTERED, COMPLETED, ABNORMAL };

typedef struct {
    FlGroup *group;
    FlTaskReports reports;
    Word callback;
    Word (*invoke)(Word, Word);
    int fallible, input_managed;
    Word *items;
    unsigned char *state;
    size_t count, runners;
    atomic_size_t next;
    atomic_int failed;
    Word error; // application payload or index of the failed callback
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
            Word value;
            if (map->state) map->state[i] = ENTERED;
            FlTaskSink saved = fl_task_bind_reports((FlTaskSink){&map->reports, (Word)i});
            FlInvokeStatus status = fl_task_enter2(map->invoke, fl_copy(map->callback), map->items[i], map->input_managed, &value);
            fl_task_bind_reports(saved);
            if (status != FL_OK) {
                // The shim consumed its inputs. A sibling's application
                // error still wins if it already stopped the group.
                if (map->state) map->state[i] = ABNORMAL;
                int expected = MAP_OK;
                if (!fl_group_cancelled(map->group) &&
                    atomic_compare_exchange_strong(&map->failed, &expected, MAP_ABNORMAL))
                    map->error = (Word)i;
                fl_group_cancel(map->group);
                return;
            }
            if (map->fallible) {
                Word result = value;
                if (fl_tag(result) == 1) {
                    // The error lives outside the output slots. No mapped
                    // value remains here after we dispose of the wrapper.
                    if (map->state) map->state[i] = ABNORMAL;
                    // DESIGN §17: only the winner retains the payload via
                    // fl_field (runtime.c). Losing errors die with the box.
                    int expected = MAP_OK;
                    if (!fl_group_cancelled(map->group) &&
                        atomic_compare_exchange_strong(&map->failed, &expected, MAP_ERROR)) {
                        map->error = fl_field(result, 0);
                        fl_group_cancel(map->group);
                    }
                    fl_drop(result);
                    return;
                }
                value = fl_take_field(result, 0);
            }
            map->items[i] = value;
            if (map->state) map->state[i] = COMPLETED;
        }
    }
}

Word fl_task_map_run(Word items, Word callback, Word limit, Word (*invoke)(Word, Word),
                     Word fallible, Word input_managed, Word output_managed, Word error_managed) {
    Map map = {.callback = callback, .invoke = invoke, .fallible = fallible, .input_managed = input_managed};
    Word cause = FL_TASK_LAUNCH_FAILED, detail = limit, outer = 0;
    if (limit <= 0) {
        cause = FL_TASK_INVALID_CONCURRENCY;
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
        items = fl_take_field(items, 1);
    }
    if (map.count) {
        // Join can skip runners, and a callback that leaves abnormally
        // consumes its input without producing output. Track every slot
        // whenever either layout is managed.
        if (input_managed || output_managed) {
            map.state = calloc(map.count, sizeof *map.state);
            if (!map.state) goto fail;
        }
        map.group = fl_group_new();
        if (!map.group) goto fail;
        map.runners = fl_workers();
        if (map.runners > (size_t)limit) map.runners = limit;
        if (map.runners > map.count) map.runners = map.count;
        for (size_t i = 0; i < map.runners; i++) {
            if (!fl_group_start(map.group, run, &map)) break;
        }
        int status = fl_group_join_status(map.group);
        if (status == FL_GROUP_OUTER_CANCELLED) {
            outer = 1;
            goto fail;
        }
        if (status != FL_GROUP_OK) {
            if (atomic_load(&map.failed) == MAP_ABNORMAL) {
                cause = FL_TASK_CHILD_RUNTIME_FAILED;
                detail = map.error;
            }
            goto fail;
        }
        if (map.reports.count) {
            cause = -1;
            goto fail;
        }
    }
    while (map.count)
        items = fl_make(1, 2, 2 | output_managed, (Word[]){map.items[--map.count], items});
    free(map.state);
    free(map.items);
    fl_drop(callback);
    return fl_task_call_ok(fl_make1(0, 1, items), 1);

fail:
    // Allocation may have failed while collecting the original inputs.
    if (map.state || input_managed) {
        for (size_t i = 0; i < map.count; i++) {
            int state = map.state ? map.state[i] : UNSTARTED;
            if ((state == UNSTARTED && input_managed) || (state == COMPLETED && output_managed))
                fl_drop(map.items[i]);
        }
    }
    free(map.state);
    free(map.items);
    fl_drop(items);
    fl_drop(callback);
    // DESIGN §17: cancellation from outside this batch is not a local
    // Error. Leave abnormally; the caller's check carries it outward.
    if (outer) {
        if (atomic_load(&map.failed) == MAP_ERROR && error_managed) fl_drop(map.error);
        fl_task_forward_reports(&map.reports);
        return fl_task_abandon();
    }
    // DESIGN §§17–18: a child Error(e) is an application failure. Every
    // other cause is a runtime failure, wrapped for the try_ variants.
    if (atomic_load(&map.failed) == MAP_ERROR) return fl_task_call_error(fl_task_try_child(map.error, error_managed, &map.reports));
    Word failure = fl_task_failure_with(cause, detail, &map.reports);
    return fl_task_call_error(fallible ? fl_task_try_runtime(failure) : failure);
}
