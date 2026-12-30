[(function_declaration) (lambda)] @function.outer
[(function_declaration body: (block) @function.inner)
 (lambda body: (block) @function.inner)]

(type_declaration) @class.outer
(type_declaration (variant)+ @class.inner)
(parameter) @parameter.outer
(parameter name: (identifier) @parameter.inner)
(arguments (_) @parameter.inner @parameter.outer)
(call) @call.outer
(call (arguments) @call.inner)
(case_expression) @conditional.outer
(case_arm) @conditional.inner
(block) @block.outer
(block (_)+ @block.inner)
[(comment) (doc_comment)] @comment.outer
(doc_text) @comment.inner
