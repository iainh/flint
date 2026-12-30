(function_declaration name: (identifier) @name) @definition.function
(constant_declaration name: (identifier) @name) @definition.constant
(type_declaration name: (identifier) @name) @definition.type
(variant name: (identifier) @name) @definition.constructor
(import name: (identifier) @name) @reference.module
(call function: (identifier) @name) @reference.call
(call function: (qualified_name name: (identifier) @name)) @reference.call
(pipeline target: (identifier) @name) @reference.call
(pipeline target: (qualified_name name: (identifier) @name)) @reference.call
