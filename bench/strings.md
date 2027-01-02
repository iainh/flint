# Strings in Flint

`flint/string` and its Unicode rules are Flint since 0.24. They replace
`src/string.c` and two generated headers. Most operations take less time than
the C did. Short case changes and reversals take longer because they build
their result in a growing writer, where C knew the final length.

Change in median time per call against the C version, over seven alternating
pairs of release builds on Linux x86-64. Both programs print the same checksum.
Short is `aB c`. ASCII is 20 copies of a 55-byte sentence. Mixed is 20 copies of
a line with accents, Cyrillic, CJK and a joined emoji.

| Operation | `flint` short | ASCII | mixed | `front` short | ASCII | mixed |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `length` | −37% | −50% | +35% | −50% | −58% | +54% |
| `uppercase` | +33% | +3% | −7% | +55% | +26% | +8% |
| `lowercase` | −8% | −83% | −62% | −1% | −82% | −60% |
| `reverse` | +78% | −30% | +94% | +87% | −22% | +123% |
| `to_graphemes` | −23% | −15% | +4% | −32% | −16% | +3% |
| `split` | −45% | −14% | −7% | −32% | −6% | −1% |
| `trim` | +22% | −19% | −18% | +16% | −18% | −19% |
| `slice` | −13% | +2% | +19% | −23% | −6% | +25% |
| `drop_end` | −18% | −55% | +31% | −27% | −61% | +46% |
| `find` | −90% | −22% | −52% | −66% | −20% | −49% |
| `ends_with` | −71% | −4% | −2% | −75% | −2% | −2% |
| `byte_slice` | −48% | −23% | −23% | −37% | +25% | +25% |

Copy [strings.fl](strings.fl) to `src/main.fl` of an empty project, build it in
release mode with each revision and run `<program> reverse mixed 4000`. Commit
`8407910` has the last C version. `front` has since stopped building a tuple per
character in `length`, which then took about 20% less time on a long text. The
table predates that.

`find` and `split` were measured again after the search itself became Flint. The
other rows predate that. A plain loop beats glibc's `memmem` on these one- and
two-byte needles. It takes 10–16% longer to look for 15 `a`s and a `b` in
1,000 `a`s, and its worst case grows with the product of the two lengths, where
`memmem` stays linear.

Ordering is slower on long text. `string.compare` also became Flint, and reads a
byte at a time. Sorting two strings that differ after 1,000 bytes takes 900 ns
instead of 155 ns in `flint` and 965 ns instead of 197 ns in `front`. Short
strings take about 10% less time than with `memcmp`.

## What made the difference

A function of any size can now read a `String` or `Bytes` that its caller keeps.
Before that, each grapheme cost a retain and a release, and `length` took nearly
four times as long as C on ASCII. Writing a piece of a string copies its bytes
straight into the writer. `uppercase` allocated a string per letter without it.

Case and grapheme properties use tables with three stages, as in Rust's
`core::unicode`, held in string constants. `src/unicode.py` generates them from
Unicode 17. Text in a pair of printable ASCII characters always splits between
them, so `reverse` needs the segmentation rules only around other characters.
