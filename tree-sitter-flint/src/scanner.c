#include "tree_sitter/parser.h"
#include <wctype.h>

void *tree_sitter_flint_external_scanner_create(void) { return NULL; }
void tree_sitter_flint_external_scanner_destroy(void *state) {}
unsigned tree_sitter_flint_external_scanner_serialize(void *state, char *buffer) { return 0; }
void tree_sitter_flint_external_scanner_deserialize(void *state, const char *buffer, unsigned length) {}

// Match Parser.binary: a tight negative literal after a newline starts
// another statement. A negative case pattern can even start on the same line.
bool tree_sitter_flint_external_scanner_scan(void *state, TSLexer *lexer, const bool *valid) {
    if (!valid[0]) return false;
    bool newline = false;
    while (iswspace(lexer->lookahead)) {
        newline |= lexer->lookahead == '\n';
        lexer->advance(lexer, true);
    }
    if (lexer->lookahead != '-') return false;
    lexer->advance(lexer, false);
    lexer->mark_end(lexer);
    lexer->result_symbol = 0;
    if (lexer->lookahead == '>' || lexer->lookahead == '.' || (newline && iswdigit(lexer->lookahead))) return false;
    while (iswspace(lexer->lookahead)) lexer->advance(lexer, false);
    if (!iswdigit(lexer->lookahead)) return true;
    while (iswalnum(lexer->lookahead) || lexer->lookahead == '_' || lexer->lookahead == '.') {
        bool exponent = lexer->lookahead == 'e';
        lexer->advance(lexer, false);
        if (exponent && lexer->lookahead == '-') lexer->advance(lexer, false);
    }
    while (iswspace(lexer->lookahead)) lexer->advance(lexer, false);
    if (lexer->lookahead != '-') return true;
    lexer->advance(lexer, false);
    return lexer->lookahead != '>';
}
