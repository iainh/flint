#include "rt.h"
#include <stdio.h>
#include <stdlib.h>

// One actor serializes all edits. Read the counters only after scope join.
static unsigned reused[2], copied[2];

Word __real_fl_array_set_or_keep(Word array, Word index, Word value);
Word __wrap_fl_array_set_or_keep(Word array, Word index, Word value) {
    if (index != 0 && index != 1) abort();
    Word result = __real_fl_array_set_or_keep(array, index, value);
    // Compare raw words without retaining the input or changing its refcount.
    if (result == array) reused[index]++;
    else copied[index]++;
    return result;
}

Word __real_fl_entry(void);
Word __wrap_fl_entry(void) {
    Word result = __real_fl_entry();
    printf("shared: %u reused, %u copied; exclusive: %u reused, %u copied\n",
           reused[0], copied[0], reused[1], copied[1]);
    return result;
}
