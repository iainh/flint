#include <stdint.h>
// SysV AMD64: one word per value. A set mask bit marks an owned child.
// Calls consume managed arguments, except the observers tag and field.
typedef int64_t Word;
Word fl_literal(const char *, Word len);
Word fl_make(Word tag, Word count, uint64_t mask, const Word *fields);
Word fl_tag(Word box);
Word fl_field(Word box, Word index);
Word fl_copy(Word owner);
void fl_drop(Word owner);
Word fl_read_line(void);
Word fl_parse(Word string);
Word fl_print(Word string);
Word fl_println(Word string);
Word fl_eprintln(Word string);
Word fl_to_string(Word number);
Word fl_concat(Word a, Word b);
Word fl_str_eq(Word a, Word b);
_Noreturn void fl_trap(const char *path, Word line, Word column, const char *reason);
Word fl_main(void);
