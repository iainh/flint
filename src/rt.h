#include <stdint.h>
// SysV AMD64 and AAPCS64: one word per value. A set mask bit marks an owned child.
// Calls consume managed arguments, except tag, field, string accessors and array_data.
typedef int64_t Word;
// Non-positive lengths produce empty arrays. Use new_managed for owned slots.
Word fl_array_new(Word len, Word initial);
Word fl_array_new_managed(Word len, Word initial);
Word fl_array_length(Word array);
Word fl_array_get(Word array, Word index);
Word fl_array_set(Word array, Word index, Word value);
Word fl_array_set_or_keep(Word array, Word index, Word value);
// Borrow the words and their contents. End the borrow before consuming the owner.
const Word *fl_array_data(Word array, Word *len);
Word fl_literal(const char *, Word len);
// Borrowed for the string's lifetime. The trailing zero is outside the length.
const char *fl_bytes(Word string);
Word fl_length(Word string);
int fl_valid_utf8(const unsigned char *bytes, uint64_t len);
Word fl_make(Word tag, Word count, uint64_t mask, const Word *fields);
Word fl_tag(Word box);
Word fl_field(Word box, Word index);
Word fl_copy(Word owner);
void fl_drop(Word owner);
Word fl_read_line(void);
Word fl_args_matches(Word value);
Word fl_parse(Word string);
Word fl_print(Word string);
Word fl_println(Word string);
Word fl_eprintln(Word string);
Word fl_to_string(Word number);
Word fl_concat(Word a, Word b);
Word fl_str_eq(Word a, Word b);
_Noreturn void fl_trap(const char *path, Word line, Word column, const char *reason);
Word fl_main(void);
