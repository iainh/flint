(comment) @comment
(doc_comment) @comment.documentation
(integer) @number
(float) @number
(string) @string
(escape_sequence) @escape
["import" "pub" "opaque" "type" "const" "fn" "let" "assert" "panic" "todo" "case" "if" "as" "echo" "use" "unsafe" "task" "all" "try_all"] @keyword
["@" "export" "deprecated" "internal" "scoped" "no_suspend" "native_only" "borrow" "noescape"] @attribute
["(" ")" "[" "]" "{" "}" "<<" ">>"] @punctuation.bracket
(bit_array_option name: _ @keyword)
["," ":" "."] @punctuation.delimiter
["=" "->" "<-" "|>" ".." "-" "!" "|" "<>" "#"] @operator
(binary_expression operator: _ @operator)
(import (identifier) @module)
(qualified_name module: (identifier) @module)
(function_declaration name: (identifier) @function)
(constant_declaration name: (identifier) @constant)
(parameter name: (identifier) @variable.parameter)
(let_statement name: (identifier) @variable)
(call function: (identifier) @function.call)
(call function: (qualified_name name: (identifier) @function.call))
(pipeline target: (identifier) @function.call)
(pipeline target: (qualified_name name: (identifier) @function.call))
((identifier) @constructor (#match? @constructor "^[A-Z]"))
(type_declaration name: (identifier) @type)
(import_item "type" (identifier) @type)
(type_parameter) @type.parameter
(named_type name: (identifier) @type)
(named_type name: (qualified_name name: (identifier) @type))
(variant_field label: (identifier) @property)
(parameter label: (identifier) @property)
(labelled_argument label: (identifier) @property)
(labelled_pattern label: (identifier) @property)
(field_access name: (identifier) @property)
(tuple_index) @number
"concurrency" @property
