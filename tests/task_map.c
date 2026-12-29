// cc -DFLINT_NO_MAIN -Isrc -pthread tests/task_map.c src/{runtime,pool,task_map}.c
#include "rt.h"
#include "pool.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <pthread.h>
#include <unistd.h>

Word fl_task_map_limit(Word items, Word callback, Word limit);
Word fl_task_try_map_limit(Word items, Word callback, Word limit);

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static int gated, first, third, active, peak, calls;

Word fl_invoke_map(Word callback, Word item) {
    pthread_mutex_lock(&lock);
    calls++;
    if (++active > peak) peak = active;
    // ROADMAP 0.7: hold 200 in cleanup until the other runner has
    // returned 100's result and entered the next call. No timing races.
    if (gated && item == 100)
        while (!first) pthread_cond_wait(&changed, &lock);
    Word tax = item * fl_field(callback, 0) / 100;
    if (gated && item == 200) {
        first = 1;
        pthread_cond_broadcast(&changed);
        while (!third) pthread_cond_wait(&changed, &lock);
    }
    if (gated && item == -199) {
        third = 1;
        pthread_cond_broadcast(&changed);
    }
    fl_drop(callback);
    active--;
    pthread_mutex_unlock(&lock);
    return tax;
}

Word fl_invoke_try_map(Word callback, Word item) {
    Word tax = fl_invoke_map(callback, item);
    if (item == -1) return fl_make(1, 1, 0, (Word[]){-73});
    return fl_make(0, 1, 0, &tax);
}

static Word list(const Word *values, int n) {
    Word items = fl_make(0, 0, 0, NULL);
    while (n) items = fl_make(1, 2, 2, (Word[]){values[--n], items});
    return items;
}

static void check_error(Word result, Word tag, Word detail) {
    assert(fl_tag(result) == 1);
    Word error = fl_field(result, 0);
    fl_drop(result);
    assert(fl_tag(error) == tag && fl_field(error, 0) == detail);
    fl_drop(error);
}

int main(void) {
    alarm(15);
    Word callback = fl_make(0, 1, 0, (Word[]){13});
    Word items = list((Word[]){200, 100, -199, 0}, 4);
    Word expected[] = {26, 13, -25, 0};
    for (int fallible = 0; fallible <= 1; fallible++) {
        Word (*map)(Word, Word, Word) = fallible ? fl_task_try_map_limit : fl_task_map_limit;
        calls = peak = first = third = 0;
        gated = fl_workers() >= 2;
        // DESIGN §17: validate before inspecting even an empty list.
        for (Word limit = -1; limit <= 0; limit++) {
            check_error(map(list(NULL, 0), fl_copy(callback), limit), 0, limit);
            check_error(map(fl_copy(items), fl_copy(callback), limit), 0, limit);
        }
        Word empty = map(list(NULL, 0), fl_copy(callback), INT64_MAX);
        assert(!calls && fl_tag(empty) == 0);
        Word nil = fl_field(empty, 0);
        assert(fl_tag(nil) == 0);
        fl_drop(nil);
        fl_drop(empty);

        Word result = map(fl_copy(items), fl_copy(callback), 2);
        assert(!active && peak == (gated ? 2 : 1) && calls == 4);
        assert(fl_tag(result) == 0);
        Word values = fl_field(result, 0);
        fl_drop(result);
        for (int i = 0; i < 4; i++) {
            assert(fl_tag(values) == 1 && fl_field(values, 0) == expected[i]);
            Word tail = fl_field(values, 1);
            fl_drop(values);
            values = tail;
        }
        assert(fl_tag(values) == 0);
        fl_drop(values);
    }
    fl_drop(items);

    // DESIGN §18: even the rest of an already reserved range must stop.
    gated = calls = peak = 0;
    Word batch[64] = {100, -1, 200};
    check_error(fl_task_try_map_limit(list(batch, 64), callback, 1), 2, -73);
    assert(calls == 2 && peak == 1 && !active);
    return 0;
}
