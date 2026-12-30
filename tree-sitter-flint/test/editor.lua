-- Run from tree-sitter-flint with nvim -l test/editor.lua.
local ts = vim.treesitter
local library = vim.fn.tempname() .. '.so'
local build = vim.system({ 'tree-sitter', 'build', '-o', library }):wait()
assert(build.code == 0, build.stderr)
ts.language.add('flint', { path = library })
for _, path in ipairs(vim.fn.glob('queries/*.scm', false, true)) do
  ts.query.set('flint', vim.fn.fnamemodify(path, ':t:r'), table.concat(vim.fn.readfile(path), '\n'))
end

vim.api.nvim_buf_set_lines(0, 0, -1, false, {
  '//// # Example',
  '/// Call `inc` with **n**.',
  '// `ordinary`',
  'fn run(n: Int) {',
  '  inc(n)',
  '}',
  'pub fn inc(n) { n + 1 }',
})
local parser = ts.get_parser(0, 'flint')
local root = parser:parse(true)[1]:root()
assert(not root:has_error())
local function captured(query, name, text)
  local q = ts.query.get('flint', query)
  for id, node in q:iter_captures(root, 0) do
    if q.captures[id] == name and ts.get_node_text(node, 0) == text then return end
  end
  error('Missing @' .. name .. ' for ' .. text)
end
captured('indents', 'indent.begin', '{\n  inc(n)\n}')
captured('indents', 'indent.branch', '}')
captured('folds', 'fold', 'fn run(n: Int) {\n  inc(n)\n}')
captured('textobjects', 'parameter.outer', 'n: Int')
captured('textobjects', 'call.outer', 'inc(n)')
captured('injections', 'injection.content', 'Call `inc` with **n**.')
assert(parser:language_for_range({ 2, 4, 2, 5 }):lang() == 'flint')
local inline = parser:language_for_range({ 1, 10, 1, 11 })
assert(inline:lang() == 'markdown_inline')
local syntax = inline:tree_for_range({ 1, 10, 1, 11 }):root():sexpr()
assert(syntax:find('code_span') and syntax:find('strong_emphasis'))

-- Remove and restore the closing parenthesis in the same buffer.
vim.api.nvim_buf_set_text(0, 4, 7, 4, 8, {})
root = parser:parse()[1]:root()
assert(root:has_error())
captured('tags', 'definition.function', 'pub fn inc(n) { n + 1 }')
vim.api.nvim_buf_set_text(0, 4, 7, 4, 7, { ')' })
assert(not parser:parse()[1]:root():has_error())
