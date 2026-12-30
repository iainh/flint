// Concrete syntax for src/parser.zig, before pipes, lists and use are lowered.
const series = item => seq(item, repeat(seq(',', item)), optional(','));
const args = item => seq('(', optional(series(item)), ')');
const list = item => seq('[', optional(seq(item, repeat(seq(',', item)),
  optional(seq(',', '..', field('tail', item))), optional(','))), ']');

module.exports = grammar({
  name: 'flint',
  word: $ => $.identifier,
  extras: $ => [/\s/, $.comment, $.doc_comment],
  externals: $ => [$._subtract],
  inline: $ => [$._part],

  rules: {
    source_file: $ => repeat(choice($.import, $.type_declaration, $.function_declaration)),
    comment: _ => token(seq('//', /[^\n]*/)),
    doc_comment: $ => seq(token(prec(1, /\/\/\/\/? ?/)), $.doc_text),
    doc_text: _ => token.immediate(/[^\r\n]*/),
    identifier: _ => /[a-zA-Z_][a-zA-Z_0-9]*/,
    integer: _ => /[0-9]+/,
    // Tree-sitter excludes NUL from negated classes. Flint strings allow it.
    // Inside quotes, // and /// are text even when a comment would match more bytes.
    string: $ => seq('"', repeat(choice(token.immediate(prec(2, /[^"\\]+/)), token.immediate(/\x00/), $.escape_sequence)), '"'),
    escape_sequence: _ => token.immediate(/\\[nrt"\\]/),
    import: $ => seq('import', repeat(seq($.identifier, '/')), field('name', $.identifier)),
    // Task syntax uses contextual names, not reserved words.
    _part: $ => choice($.identifier, alias('task', $.identifier), alias('all', $.identifier),
      alias('try_all', $.identifier), alias('concurrency', $.identifier)),
    _name: $ => choice($._part, $.qualified_name),
    qualified_name: $ => seq(field('module', $._part), '.', repeat(seq(field('module', $._part), '.')), field('name', $._part)),

    type_declaration: $ => seq(optional('pub'), 'type', field('name', $.identifier),
      optional(seq('(', series($.type_parameter), ')')), '{', repeat1($.variant), '}'),
    type_parameter: _ => /[a-z][a-zA-Z_0-9]*/,
    variant: $ => seq(field('name', $.identifier), optional(args($.variant_field))),
    variant_field: $ => seq(optional(seq(field('label', $.identifier), ':')), $._type),
    _type: $ => choice($.named_type, $.function_type),
    named_type: $ => seq(field('name', $._name), optional(args($._type))),
    function_type: $ => seq(repeat($.contract), 'fn', args($._type), '->', field('result', $._type)),

    contract: _ => seq('@', choice('native_only', 'no_suspend')),
    export: $ => seq('@', 'export', '(', 'c', ',', $.string, optional(','), ')'),
    parameter_attribute: _ => seq('@', choice('borrow', 'noescape')),
    parameter: $ => seq(repeat($.parameter_attribute), field('name', $.identifier),
      optional(seq(':', field('type', $._type)))),
    function_declaration: $ => seq(repeat(choice($.contract, $.export)), optional('pub'),
      'fn', field('name', $.identifier), $._signature, field('body', $.block)),
    _signature: $ => seq($.parameters, optional(seq('->', field('result', $._type)))),
    parameters: $ => args($.parameter),
    lambda: $ => seq('fn', $._signature, field('body', $.block)),
    block: $ => seq('{', repeat(choice($.let_statement, $.use_statement, $._expression)), '}'),
    let_statement: $ => seq('let', field('name', $.identifier), '=', field('value', $._expression)),
    use_statement: $ => seq('use', optional(seq($.parameter, repeat(seq(',', $.parameter)))),
      '<-', choice($.call, $.pipeline)),

    _expression: $ => choice($._operand, $.pipeline),
    _operand: $ => choice($._name, $.integer, $.string, $.list, $.call, $.lambda, $.block,
      $.unsafe_block, $.task_group, $.case_expression, $.parenthesized_expression,
      $.negation, $.binary_expression),
    parenthesized_expression: $ => seq('(', $._expression, ')'),
    unsafe_block: $ => seq('unsafe', $.block),
    list: $ => list($._expression),
    call: $ => prec(6, seq(field('function', $._name), $.arguments)),
    arguments: $ => args(choice($._expression, $.concurrency_limit)),
    concurrency_limit: $ => seq('concurrency', ':', $._expression),
    task_group: $ => prec(1, seq('task', '.', choice('all', 'try_all'), '{', series($._expression), '}')),
    pipeline: $ => prec.left(seq(field('input', $._expression), '|>', field('target', choice($._name, $.call)))),
    negation: $ => prec(5, seq('-', $._operand)),
    binary_expression: $ => choice(...[
      ['==', '!='], ['<', '<=', '>', '>='], ['+', alias($._subtract, '-')], ['*', '/', '%'],
    ].map((operators, i) => prec.left(i + 1, seq(field('left', $._operand),
      field('operator', choice(...operators)), field('right', $._operand))))),

    case_expression: $ => seq('case', field('subject', $._expression), '{', repeat1($.case_arm), '}'),
    case_arm: $ => seq(field('pattern', $._pattern), '->', field('body', $._expression)),
    _pattern: $ => choice($._name, $.constructor_pattern, $.list_pattern, $.string, $.integer, $.negative_pattern),
    negative_pattern: $ => seq('-', $.integer),
    constructor_pattern: $ => seq(field('name', $._name), args($._pattern)),
    list_pattern: $ => list($._pattern),
  },
});
