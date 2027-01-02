#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
// SysV AMD64 and AAPCS64: one word per value. A set mask bit marks an owned child.
// Calls consume managed arguments, except *_borrow, tag, field, string accessors and array_data.
// object.zig and llvm_backend.zig emit three aligned words for read-only
// boxes: UINT64_MAX, 0, then a zero-extended u32 tag (little-endian).
// Strings use tag zero followed by a length word and NUL-terminated bytes.
// The length excludes the terminator. The executable or library owns
// these objects until unload.
typedef int64_t Word;
Word fl_champ_slot(Word hash, Word shift);
Word fl_champ_at(Word node, Word slot);
Word fl_champ_put(Word node, Word slot, Word child);
// Non-positive lengths produce empty arrays. Use new_managed for owned slots.
Word fl_array_new(Word len, Word initial);
Word fl_array_new_managed(Word len, Word initial);
Word fl_array_length(Word array);
Word fl_array_length_borrow(Word array);
Word fl_array_get(Word array, Word index);
Word fl_array_get_tag(Word array, Word index);
Word fl_array_get_scalar(Word array, Word index);
Word fl_array_get_tag_borrow(Word array, Word index);
Word fl_array_get_scalar_borrow(Word array, Word index);
Word fl_array_set(Word array, Word index, Word value);
Word fl_array_set_or_keep(Word array, Word index, Word value);
// Borrow the words and their contents. End the borrow before consuming the owner.
const Word *fl_array_data(Word array, Word *len);
Word fl_literal(const char *, Word len);
// POSIX getline(3) on every C library, without the stream lock. Hold
// flockfile (or _lock_file on Windows) around calls. -1 means EOF or error.
int64_t fl_getline(char **line, size_t *capacity, FILE *in);
// Private read buffer for files and pipes. Start zeroed. On error free
// storage; on success finish consumes it and returns immutable Bytes.
typedef struct {
    void *storage;
    char *data;
    uint64_t len, cap;
} FlBuffer;
int fl_buffer_grow(FlBuffer *buffer, uint64_t capacity);
// Start a buffer from text, consumed, with room for at least capacity
// bytes. Exclusive text keeps its allocation. On failure free storage.
int fl_buffer_reuse(FlBuffer *buffer, Word text, uint64_t capacity);
// Trims spare capacity unless the caller first sets cap to len.
Word fl_buffer_finish(FlBuffer *buffer);
// Borrowed for the string's lifetime. The trailing zero is outside the length.
const char *fl_bytes(Word string);
Word fl_length(Word string);
int fl_valid_utf8(const unsigned char *bytes, uint64_t len);
Word fl_make(Word tag, Word count, uint64_t mask, const Word *fields);
// Tag, ownership mask and up to four fields fit in argument registers on
// both SysV AMD64 and AAPCS64. These consume fields just like fl_make.
Word fl_make1(Word tag, uint64_t mask, Word a);
Word fl_make2(Word tag, uint64_t mask, Word a, Word b);
Word fl_make3(Word tag, uint64_t mask, Word a, Word b, Word c);
Word fl_make4(Word tag, uint64_t mask, Word a, Word b, Word c, Word d);
Word fl_tag(Word box);
// DESIGN §22: fl_field retains a managed child and leaves the box live.
// fl_take_field consumes the box and returns an owned field.
Word fl_field_borrow(Word box, Word index);
Word fl_field(Word box, Word index);
// Whether the box owns field index (its mask bit).
Word fl_field_owned(Word box, Word index);
Word fl_take_field(Word box, Word index);
// Consume the box. The caller has read these managed fields and now owns
// one reference for each slot in the mask.
void fl_take_fields(Word box, uint64_t slots);
Word fl_copy(Word owner);
void fl_drop(Word owner);
// Borrow the capture graph. SIZE_MAX means the admission budget was exceeded.
size_t fl_task_capture_bytes(Word owner, size_t limit);
// The byte after the array flag says how the last drop releases an object.
// Emitted constants are always FL_KIND_BOX.
enum { FL_KIND_BOX = 0, FL_KIND_EXTERNAL = 1 };
// A box of one scalar field, id, whose last drop calls release(data)
// instead of walking fields. Call fl_drop outside every runtime lock.
Word fl_external_new(Word id, void (*release)(void *), void *data);
void *fl_external_data(Word object);
Word fl_list_restore(Word prefix, Word suffix);
Word fl_list_push(Word out, Word items, Word mask);
// Bit arrays own one immutable byte buffer. Slices borrow the same storage
// through a new owner and retain their exact bit offset and length.
typedef struct { const unsigned char *data; Word start, len; } FlBits;
static inline FlBits fl_bits(Word bits) {
    return (FlBits){(const unsigned char *)fl_bytes(fl_field_borrow(bits, 0)),
                    fl_field_borrow(bits, 1), fl_field_borrow(bits, 2)};
}
// Caller checked that 1..8 bits fit. Return them right-aligned.
static inline unsigned fl_chunk(FlBits b, Word at, unsigned n) {
    Word pos = b.start + at;
    unsigned offset = pos % 8;
    unsigned pair = (unsigned)b.data[pos / 8] << 8;
    if (offset + n > 8) pair |= b.data[pos / 8 + 1];
    return (pair >> (16 - offset - n)) & ((1u << n) - 1);
}
int fl_bits_prefix(FlBits bits, FlBits prefix);
Word fl_bit_array_empty(void);
Word fl_bit_array_from_string(Word text);
Word fl_bit_array_to_string(Word bits);
Word fl_bit_array_bit_size(Word bits);
Word fl_bit_array_byte_size(Word bits);
Word fl_bit_array_slice(Word bits, Word position, Word length);
Word fl_bit_array_concat(Word list);
Word fl_bit_array_inspect(Word bits);
Word fl_bit_array_starts_with(Word bits, Word prefix);
Word fl_bit_array_push_int(Word acc, Word value, Word size, Word flags);
Word fl_bit_array_push_float(Word acc, Word value, Word size, Word flags);
Word fl_bit_array_push_bits(Word acc, Word value, Word size, Word flags);
Word fl_bit_array_push_string(Word acc, Word value, Word size, Word flags);
Word fl_bit_array_push_codepoint(Word acc, Word value, Word size, Word flags);
Word fl_bit_array_int_at(Word bits, Word offset, Word width, Word flags);
Word fl_bit_array_tail_at(Word bits, Word offset);
Word fl_bit_array_read_int(Word bits, Word size, Word flags);
Word fl_bit_array_read_float(Word bits, Word size, Word flags);
Word fl_bit_array_read_bits(Word bits, Word size, Word flags);
Word fl_bit_array_read_string(Word bits, Word text, Word flags);
Word fl_bit_array_read_codepoint(Word bits, Word size, Word flags);
// Immediate matches own the aligned string in bits 1..63. Bit 0 is the
// Result tag (Ok = 0, Error = 1). Clear it before using or dropping the word.
Word fl_read_line_raw(void);
Word fl_read_line(void);
Word fl_args_matches(Word value);
Word fl_args_all(void);
Word fl_bytes_read_stdin(Word count);
Word fl_bytes_read_stdin_part(Word prefix, Word limit, Word line, Word wait);
Word fl_bytes_from_string(Word text);
Word fl_bytes_to_string(Word bytes);
Word fl_bytes_length(Word bytes);
Word fl_bytes_get(Word bytes, Word index);
Word fl_bytes_get_or_borrow(Word bytes, Word index, Word fallback);
Word fl_bytes_get_or(Word bytes, Word index, Word fallback);
Word fl_bytes_skip_ascii_word_borrow(Word bytes, Word start);
Word fl_bytes_skip_ascii_word(Word bytes, Word start);
Word fl_bytes_skip_ascii_line_borrow(Word bytes, Word start);
Word fl_bytes_skip_ascii_line(Word bytes, Word start);
Word fl_bytes_skip_spaces_borrow(Word bytes, Word start);
Word fl_bytes_skip_spaces(Word bytes, Word start);
Word fl_bytes_slice(Word bytes, Word start, Word length);
Word fl_bytes_slice_utf8_or_empty(Word bytes, Word start, Word length);
Word fl_bytes_decode(Word bytes, Word offset);
Word fl_bytes_from_list(Word items);
Word fl_string_byte_length(Word text);
Word fl_string_length(Word text);
Word fl_string_slice(Word text, Word start, Word count);
Word fl_string_less_than(Word a, Word b);
Word fl_string_uppercase(Word text);
Word fl_string_lowercase(Word text);
Word fl_string_trim_start(Word text);
Word fl_string_trim_end(Word text);
Word fl_string_drop_start(Word text, Word count);
Word fl_string_drop_end(Word text, Word count);
Word fl_string_reverse(Word text);
Word fl_string_byte_slice(Word text, Word start, Word length);
Word fl_string_starts_with(Word text, Word prefix);
Word fl_prefix_borrow(Word text, Word prefix);
Word fl_suffix(Word text, Word n);
Word fl_string_ends_with(Word text, Word suffix);
Word fl_string_find(Word text, Word needle);
Word fl_string_split(Word text, Word separator);
Word fl_string_hash(Word text);
Word fl_fs_read(Word path);
Word fl_fs_read_limit(Word path, Word limit);
Word fl_fs_write(Word path, Word data);
Word fl_fs_replace(Word path, Word data);
Word fl_fs_list(Word path);
Word fl_fs_entries(Word path);
Word fl_fs_entries_with_suffix(Word path, Word suffix);
Word fl_fs_executable(void);
Word fl_fs_temp_dir(Word prefix);
Word fl_fs_mkdir(Word path);
Word fl_fs_remove(Word path);
Word fl_fs_rename(Word source, Word destination);
Word fl_fs_open_dir_at(Word parent, Word path, Word follow);
Word fl_fs_close(Word fd);
Word fl_fs_absolute_dir(Word fd);
Word fl_fs_mkdir_at(Word parent, Word path);
Word fl_fs_kind_at(Word parent, Word path);
Word fl_fs_create_at(Word parent, Word name, Word data);
Word fl_fs_open_single_at(Word parent, Word name, Word create);
Word fl_fs_read_tail(Word fd, Word count);
Word fl_fs_write_fd(Word fd, Word data);
Word fl_fs_lock_exclusive(Word fd);
Word fl_fs_remove_matching(Word parent, Word name, Word prefix);
Word fl_fs_remove_empty_at(Word parent, Word name);
Word fl_path_join(Word left, Word right);
Word fl_path_basename(Word path);
Word fl_path_dirname(Word path);
Word fl_process_run(Word program, Word args);
Word fl_process_exec(Word path, Word args);
Word fl_process_sleep_ms(Word ms);
Word fl_process_host_target(void);
Word fl_process_monotonic_ns(void);
Word fl_process_stderr_color(void);
Word fl_process_env(Word name);
Word fl_writer_new(void);
Word fl_writer_write(Word buffer, Word text);
Word fl_writer_finish(Word buffer);
Word fl_parse(Word string);
Word fl_int_base_parse(Word string, Word base);
Word fl_int_format_base(Word value, Word base);
Word fl_int_bitwise_and(Word x, Word y);
Word fl_int_bitwise_or(Word x, Word y);
Word fl_int_bitwise_exclusive_or(Word x, Word y);
Word fl_int_bitwise_not(Word x);
Word fl_int_bitwise_shift_left(Word x, Word count);
Word fl_int_bitwise_shift_right(Word x, Word count);
Word fl_int_to_float(Word value);
Word fl_float_parse(Word text);
Word fl_float_to_string(Word value);
Word fl_float_truncate(Word value);
Word fl_float_from_int(Word value);
Word fl_float_do_power(Word base, Word exponent);
Word fl_float_do_log(Word value);
Word fl_float_exponential(Word value);
Word fl_float_random(void);
Word fl_float_literal_bits(Word text);
Word fl_float_add(Word a, Word b);
Word fl_float_sub(Word a, Word b);
Word fl_float_mul(Word a, Word b);
Word fl_float_div(Word a, Word b);
Word fl_float_lt(Word a, Word b);
Word fl_float_le(Word a, Word b);
Word fl_float_gt(Word a, Word b);
Word fl_float_ge(Word a, Word b);
Word fl_float_eq(Word a, Word b);
Word fl_float_ne(Word a, Word b);
Word fl_float_neg(Word a);
Word fl_float_ceiling(Word a);
Word fl_equal(Word a, Word b, Word schema);
Word fl_hash(Word item, Word schema);
Word fl_dict_get_borrow(Word dict, Word item, Word schema);
Word fl_inspect(Word item, Word schema);
Word fl_int_random(Word limit);
Word fl_print(Word string);
Word fl_println(Word string);
Word fl_print_error(Word string);
Word fl_println_error(Word string);
Word fl_echo(Word value, Word message, Word location, Word schema);
_Noreturn Word fl_assert_fail(Word test, Word message, Word location);
_Noreturn Word fl_panic(Word kind, Word message, Word location);
Word fl_to_string(Word number);
Word fl_concat(Word a, Word b);
Word fl_concat_many(Word count, const Word *parts);
Word fl_str_eq_borrow(Word a, Word b);
Word fl_str_eq(Word a, Word b);
_Noreturn void fl_trap(const char *path, Word line, Word column, const char *reason);
Word fl_entry(void);
Word fl_process_set_exit_status(Word code);
Word fl_exit_status(void);
