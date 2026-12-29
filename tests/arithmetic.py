"""Signed 64-bit cases shared by host, QEMU and native ARM64 runs."""

MIN, MAX = -(2**63), 2**63 - 1

# DESIGN §14. Each pair crosses one boundary by a single unit. Python //
# rounds negative quotients down, so divide magnitudes before applying signs.
limit = MAX // 15
CASES = [
    ('x + y', MAX - 1, 1, MAX), ('x + y', MAX, 1, 'integer overflow'),
    ('x + y', MIN + 1, -1, MIN), ('x + y', MIN, -1, 'integer overflow'),
    ('x - y', MIN + 1, 1, MIN), ('x - y', MIN, 1, 'integer overflow'),
    ('x - y', MAX - 1, -1, MAX), ('x - y', MAX, -1, 'integer overflow'),
    ('-x', MIN + 1, 0, MAX), ('-x', MIN, 0, 'integer overflow'),
    ('x * y', MAX // 2, 2, MAX - 1), ('x * y', MAX // 2 + 1, 2, 'integer overflow'),
    ('x * y', MIN // 2, 2, MIN), ('x * y', MIN // 2 - 1, 2, 'integer overflow'),
    ('x * y / 100', limit, 15, limit * 15 // 100),
    ('x * y / 100', limit + 1, 15, 'integer overflow'),
    ('x * y / 100', -limit, 15, -(limit * 15 // 100)),
    ('x * y / 100', -limit - 1, 15, 'integer overflow'),
    ('x / y', MIN + 1, -1, MAX), ('x / y', MIN, -1, 'integer overflow'),
    ('x / y', MIN, -2, 2**62), ('x % y', MIN, -1, 0),
    ('x / y', -7, 3, -2), ('x % y', -7, 3, -1),
    ('x / y', 7, 0, 'division by zero'), ('x % y', 7, 0, 'remainder by zero'),
]
