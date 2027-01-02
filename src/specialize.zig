//! DESIGN §15. Infer a module binding group before instantiating its uses
//! (Damas and Milner, Principal type-schemes for functional programs, 1982).
//! Local lets never generalize. An annotation variable is a distinct rigid
//! constant while checking its definition and a fresh unknown at each use.
//! The parsed trees may belong to a persistent snapshot; never mutate them.
const std = @import("std");
const m = @import("model.zig");
const diag = @import("diagnostics.zig");
const A = std.mem.Allocator;
const List = std.ArrayList;
const Str = m.Str;
const Loc = m.Loc;
const Expr = *const m.Expr;
const Error = error{ OutOfMemory, InvalidProgram };
const fmt = std.fmt.allocPrint;
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

const Ty = *Type;
const Sub = std.AutoHashMapUnmanaged(Ty, Ty);
const Type = struct {
    name: Str,
    args: []const Ty,
    link: ?Ty = null,
    fixed_at: ?Loc = null,
    rigid: bool = false,

    fn root(t: Ty) Ty {
        if (t.link) |u| t.link = u.root();
        return t.link orelse t;
    }
    fn variable(t: Ty) bool {
        return t.rigid or t.name.len == 0;
    }
    fn displayName(t: Ty) Str {
        // The 0: marker bypasses import lookup for resolved types. Keep
        // the module qualifier to distinguish same-named types in errors.
        return if (std.mem.startsWith(u8, t.name, "0:")) t.name[2..] else t.name;
    }
    fn contains(t: Ty, v: Ty) bool {
        const r = t.root();
        if (r == v) return true;
        for (r.args) |x| if (x.contains(v)) return true;
        return false;
    }
    fn same(t: Ty, u: Ty) bool {
        if (t == u) return true;
        if (!eq(t.name, u.name) or t.args.len != u.args.len) return false;
        for (t.args, u.args) |x, y| if (!x.same(y)) return false;
        return true;
    }
    // DESIGN §13: encode exactly the concrete tree compared by same. Hex
    // keeps qualified names symbol-safe; arity delimits nested arrows.
    fn identity(t: Ty, a: A) !Str {
        var out: List(u8) = .empty;
        try t.encode(a, &out);
        return out.items;
    }
    fn encode(t: Ty, a: A, out: *List(u8)) !void {
        try out.print(a, "{x}_{d}_", .{ t.name, t.args.len });
        for (t.args) |arg| try arg.encode(a, out);
    }
    fn generic(t: Ty) bool {
        const r = t.root();
        if (r.variable()) return true;
        for (r.args) |x| if (x.generic()) return true;
        return false;
    }
    fn bind(t: Ty, a: A, sub: *Sub, u: Ty) !void {
        const r = t.root();
        if (r.variable()) return sub.put(a, r, u);
        for (r.args, u.args) |x, y| try x.bind(a, sub, y);
    }
    fn result(t: Ty) Ty {
        return t.args[t.args.len - 1];
    }
};
const Binding = struct { name: Str, ty: Ty, variant: ?Str = null, fact: Fact = .unknown, origin: ?Loc = null };
const Lambda = struct { base: usize, captures: List(Binding) = .empty };
const Projection = struct { constructor: Str, index: u32, check_tag: bool = false };
const Use = struct {
    sig: Ty,
    target: ?*Function = null,
    local: bool = false,
    generic_ctor: bool = false,
    captures: []const Binding = &.{},
    projection: ?Projection = null,
    update_base: ?Ty = null,
    returned_pipe: ?Expr = null,
    prints_int: bool = false,
};

// A replayed type and a freshly inferred one need not share any nodes.
// Index concrete demands structurally, preserving first-use emission order
// without scanning every preceding layout on every replayed reference.
const Concrete = struct {
    pub fn hash(ctx: Concrete, t: Ty) u32 {
        var h = std.hash.Wyhash.hash(t.args.len, t.name);
        for (t.args) |arg| h = (h ^ ctx.hash(arg)) *% 0x100000001b3;
        return @truncate(h);
    }
    pub fn eql(_: Concrete, t: Ty, u: Ty, _: usize) bool {
        return t.same(u);
    }
};

// Concrete definitions have exactly one instance. Its body is reusable, but
// its requests for generic instances, closure variants and layouts must run
// again in order: another module may now be the first (or only) other user.
const Target = struct { mod: usize, name: Str };
const Demand = struct { target: Target, depth: usize };
const Event = union(enum) {
    call: struct { target: Target, sig: Ty, loc: Loc },
    data: Ty,
    collection: struct { loc: Loc, ty: Ty },
    family: struct { loc: Loc, sig: Ty },
    closure: struct { sig: Ty, variant: m.Variant, arm: m.Arm },
};
const Plan = struct {
    demands: []const Demand,
    events: []const Event,
    output: []const m.FnDecl,
    types: []const m.TypeDecl,

    fn emit(plan: Plan, c: *Check, mod: usize) !void {
        for (plan.events) |event| switch (event) {
            .call => |x| _ = try c.instance(c.target(x.target), x.sig, x.loc),
            .data => |t| _ = try c.dataSuffix(t),
            .collection => |x| _ = try c.collectionId(x.loc, x.ty),
            .family => |x| _ = try c.family(x.loc, x.sig),
            .closure => |x| {
                const fam = try c.family(x.variant.loc, x.sig);
                try fam.variants.append(c.a, x.variant);
                try fam.arms.append(c.a, x.arm);
            },
        };
        try c.scopes[mod].output.appendSlice(c.a, plan.output);
        try c.scopes[mod].types.appendSlice(c.a, plan.types);
    }
};

// Plan contains only trees (including fully substituted types), never links
// to a Function, a unification graph or a parser arena. Copy all leaves too:
// navigation can replace a file between two identical checks.
const own = m.own;
const Files = @FieldType(@import("project.zig").Snapshot, "files");

pub const Editor = struct {
    const max_bytes = 64 * 1024 * 1024;
    const Entry = struct {
        name: Str,
        text: ?Str,
        plans: []?Plan,
        importers: List(usize) = .empty,
        // Lint facts for this module's bodies in the saved generation. A
        // reused module and all its imports are unchanged, so are its facts.
        facts: LintFacts = .{},
    };
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    entries: []Entry = &.{},
    // The saved generation collected lint facts.
    linted: bool = false,

    pub fn clear(self: *Editor) void {
        self.arena.deinit();
        self.* = .{};
    }

    // A single successful generation, not a history of edits. Module order
    // identifies targets; embedded sources are fixed by this executable.
    pub fn unchanged(self: *Editor, a: A, modules: []const m.Module, files: Files) !?[]const bool {
        if (modules.len != self.entries.len or modules.len == 0) return null;
        const mask = try a.alloc(bool, modules.len);
        var dirty: List(usize) = .empty;
        for (modules, self.entries, 0..) |mod, entry, i| {
            if (!eq(mod.name, entry.name) or (entry.text != null) != (i < files.len)) return null;
            mask[i] = if (entry.text) |text| eq(text, files[i].text) else true;
            if (!mask[i]) try dirty.append(a, i);
        }
        // Edges in a changed file can differ, but every still-clean
        // importer has exactly the edges it had in the saved generation.
        while (dirty.pop()) |i| for (self.entries[i].importers.items) |j| {
            if (!mask[j]) continue;
            mask[j] = false;
            try dirty.append(a, j);
        };
        return if (std.mem.findScalar(bool, mask, true) != null) mask else null;
    }

    /// With facts, reuse needs a generation that also collected them.
    pub fn lowerChanged(self: *Editor, a: A, d: *m.Diagnostic, modules: []const m.Module, files: Files, reuse: ?[]const bool, facts: ?*LintFacts) ![]const m.Module {
        if (reuse) |mask| if (facts == null or self.linted) {
            const out = try run(a, d, modules, null, null, self, mask, facts);
            if (facts) |collected| for (mask, self.entries) |kept, entry| if (kept) {
                try collected.discarded.appendSlice(a, entry.facts.discarded.items);
                try collected.wildcards.appendSlice(a, entry.facts.wildcards.items);
                try collected.signatures.appendSlice(a, entry.facts.signatures.items);
            };
            return out;
        };
        self.clear();
        errdefer self.clear();
        const storage = self.arena.allocator();
        var ids: std.StringHashMapUnmanaged(usize) = .empty;
        self.entries = try storage.alloc(Entry, modules.len);
        for (modules, self.entries, 0..) |mod, *entry, i| {
            try ids.put(a, mod.name, i);
            entry.* = .{
                .name = try own(storage, mod.name),
                .text = if (i < files.len) try own(storage, files[i].text) else null,
                .plans = try storage.alloc(?Plan, mod.functions.len),
            };
            @memset(entry.plans, null);
        }
        for (modules, 0..) |mod, i| for (mod.imports) |imp| {
            if (ids.get(imp.name)) |j| try self.entries[j].importers.append(storage, i);
        };
        const out = try run(a, d, modules, null, null, self, null, facts);
        if (facts) |collected| {
            for (collected.discarded.items) |x| if (moduleAt(modules, x.loc.path)) |i| try self.entries[i].facts.discarded.append(storage, try own(storage, x));
            for (collected.wildcards.items) |x| if (moduleAt(modules, x.loc.path)) |i| try self.entries[i].facts.wildcards.append(storage, try own(storage, x));
            for (collected.signatures.items) |x| if (moduleAt(modules, x.loc.path)) |i| try self.entries[i].facts.signatures.append(storage, try own(storage, x));
            self.linted = true;
        }
        if (self.arena.queryCapacity() > max_bytes) self.clear();
        return out;
    }
};

fn moduleAt(modules: []const m.Module, path: Str) ?usize {
    for (modules, 0..) |mod, i| if (eq(mod.path, path)) return i;
    return null;
}

const Function = struct {
    mod: usize,
    decl: m.FnDecl,
    sig: Ty,
    vars: std.StringHashMapUnmanaged(Ty) = .empty,
    holes: std.AutoHashMapUnmanaged([*]const u8, Ty) = .empty,
    uses: std.AutoHashMapUnmanaged(Expr, Use) = .empty,
    generic_patterns: std.AutoHashMapUnmanaged(*const m.Pattern, Ty) = .empty,
    index: usize = 0,
    low: usize = 0,
    done: bool = false,
    instances: List(Instance) = .empty,
    polymorphic: bool = false,
    demands: List(Demand) = .empty,
    save: ?*?Plan = null,
    cached: ?Plan = null,

    fn id(f: *Function) Target {
        return .{ .mod = f.mod, .name = f.decl.name };
    }
};
const Decl = struct { loc: Loc, public: bool, sig: Ty, target: ?*Function = null };
const Scope = struct {
    values: std.StringHashMapUnmanaged(Decl) = .empty,
    types: List(m.TypeDecl) = .empty,
    output: List(m.FnDecl) = .empty,
};
const Data = struct { mod: usize, decl: m.TypeDecl, scheme: Ty };
const DataInstance = struct { ty: Ty, suffix: Str };
const Edge = struct { from: Ty, to: Ty, grows: bool, loc: Loc };
const UnifyOutcome = enum { ok, mismatch, arity, rigid, infinite };

const Expectation = union(enum) {
    plain,
    return_type: Str,
    argument: struct { callee: Str, index: usize },
    case_branch,
    case_guard,
    let_annotation: Str,
    binary_op: Str,
    unary_neg,
    pattern,
    record_update: Str,
    list_element,
    bit_size,
    bit_segment,
    message: Str,
    alternative_binding: Str,
};

fn ordinal(a: A, n: usize) !Str {
    const mod100 = n % 100;
    const suffix: Str = if (mod100 >= 11 and mod100 <= 13) "th" else switch (n % 10) {
        1 => "st",
        2 => "nd",
        3 => "rd",
        else => "th",
    };
    return fmt(a, "{d}{s}", .{ n, suffix });
}

fn cleanCallee(a: A, raw: Str) !Str {
    if (eq(raw, "0callee")) return "pipe target";
    if (std.mem.startsWith(u8, raw, "0:")) return raw[2..];
    if (std.mem.find(u8, raw, ".0")) |dot| return fmt(a, "{s}{s}", .{ raw[0 .. dot + 1], raw[dot + 2 ..] });
    return raw;
}

fn expectationForCall(name: Str, index: usize) Expectation {
    if (eq(name, "concat$")) return .{ .binary_op = "<>" };
    if (eq(name, "List$Cons") or eq(name, "Cons$")) return .list_element;
    if (std.mem.startsWith(u8, name, m.bit_prefix)) return .bit_segment;
    if (tupleArity(name) != null) return .plain;
    return .{ .argument = .{ .callee = name, .index = index } };
}

fn expectationPhrase(a: A, why: Expectation) !Str {
    return switch (why) {
        .plain => "",
        .return_type => |name| if (name.len == 0) " in anonymous function return value" else try fmt(a, " in return value of '{s}'", .{name}),
        .argument => |arg| try fmt(a, " in {s} argument to '{s}'", .{ try ordinal(a, arg.index), try cleanCallee(a, arg.callee) }),
        .case_branch => " in case branch",
        .case_guard => " in case guard",
        .let_annotation => |name| if (name.len == 0 or eq(name, "_")) " in 'let' annotation" else try fmt(a, " in 'let {s}' annotation", .{name}),
        .binary_op => |op| try fmt(a, " in '{s}' expression", .{op}),
        .unary_neg => " in unary '-' expression",
        .pattern => " in pattern",
        .record_update => |ctor| try fmt(a, " in '{s}' record update", .{try cleanCallee(a, ctor)}),
        .list_element => " in list element",
        .bit_size => " in bit array size",
        .bit_segment => " in bit array segment",
        .message => |kind| try fmt(a, " in '{s}' message", .{kind}),
        .alternative_binding => |name| try fmt(a, " in alternative pattern binding '{s}'", .{name}),
    };
}

const TypeFormatter = struct {
    a: A,
    used: std.StringHashMapUnmanaged(void) = .empty,
    vars: std.AutoHashMapUnmanaged(Ty, Str) = .empty,
    next_var: usize = 0,

    fn collectRigid(self: *TypeFormatter, t: Ty) !void {
        const r = t.root();
        if (r.rigid) {
            try self.used.put(self.a, r.displayName(), {});
            return;
        }
        for (r.args) |arg| try self.collectRigid(arg);
    }

    fn freshName(self: *TypeFormatter) !Str {
        while (true) {
            const idx = self.next_var;
            self.next_var += 1;
            const letter: u8 = @intCast('a' + (idx % 26));
            const round = idx / 26;
            const candidate = if (round == 0)
                try self.a.dupe(u8, &[_]u8{letter})
            else
                try fmt(self.a, "{c}{d}", .{ letter, round });
            if (!self.used.contains(candidate)) {
                try self.used.put(self.a, candidate, {});
                return candidate;
            }
        }
    }

    fn write(self: *TypeFormatter, out: *List(u8), t: Ty) !void {
        const r = t.root();
        if (eq(r.name, "<error>")) {
            try out.append(self.a, '_');
            return;
        }
        if (r.rigid) {
            try out.appendSlice(self.a, r.displayName());
            return;
        }
        if (r.name.len == 0) {
            const gop = try self.vars.getOrPut(self.a, r);
            if (!gop.found_existing) gop.value_ptr.* = try self.freshName();
            try out.appendSlice(self.a, gop.value_ptr.*);
            return;
        }
        if (eq(r.name, "fn") and r.args.len >= 1) {
            try out.appendSlice(self.a, "fn(");
            for (r.args[0 .. r.args.len - 1], 0..) |arg, i| {
                if (i != 0) try out.appendSlice(self.a, ", ");
                try self.write(out, arg);
            }
            try out.appendSlice(self.a, ") -> ");
            try self.write(out, r.args[r.args.len - 1]);
            return;
        }
        if (tupleArity(r.name) != null) {
            try out.appendSlice(self.a, "#(");
            for (r.args, 0..) |arg, i| {
                if (i != 0) try out.appendSlice(self.a, ", ");
                try self.write(out, arg);
            }
            try out.append(self.a, ')');
            return;
        }
        const raw = r.displayName();
        const name = if (eq(raw, "flint/bit_array.BitArray"))
            "BitArray"
        else if (eq(raw, "flint/bit_array.UtfCodepoint"))
            "UtfCodepoint"
        else
            raw;
        try out.appendSlice(self.a, name);
        if (r.args.len != 0) {
            try out.append(self.a, '(');
            for (r.args, 0..) |arg, i| {
                if (i != 0) try out.appendSlice(self.a, ", ");
                try self.write(out, arg);
            }
            try out.append(self.a, ')');
        }
    }

    fn format(self: *TypeFormatter, t: Ty) !Str {
        var out: List(u8) = .empty;
        try self.write(&out, t);
        return out.items;
    }
};

const Check = struct {
    a: A,
    d: *m.Diagnostic,
    inferred: ?*Inferred = null,
    mods: []const m.Module,
    scopes: []Scope,
    stack: List(*Function) = .empty,
    serial: usize = 0,
    inference_depth: usize = 0,
    families: std.array_hash_map.Custom(Ty, *Family, Concrete, true) = .empty,
    collections: std.array_hash_map.Custom(Ty, Str, Concrete, true) = .empty,
    types: List(m.TypeDecl) = .empty,
    data: std.StringHashMapUnmanaged(Data) = .empty,
    instances: std.array_hash_map.Custom(Ty, DataInstance, Concrete, true) = .empty,
    edges: List(Edge) = .empty,
    work: List(Instance) = .empty,
    events: ?*List(Event) = null,
    lint: ?*LintFacts = null,
    reuse: ?[]const bool = null,
    lint_discards: List(struct { f: *Function, loc: Loc, value: Expr, ty: Ty }) = .empty,
    lint_matches: List(struct { f: *Function, match: Expr, ty: Ty }) = .empty,
    poison_ty: ?Ty = null,

    fn poison(c: *Check) Error!Ty {
        if (c.poison_ty) |t| return t;
        const t = try c.atom("<error>");
        c.poison_ty = t;
        return t;
    }

    fn isPoison(t: Ty) bool {
        return eq(t.root().name, "<error>");
    }

    fn recordError(c: *Check, err: Error) Error!void {
        if (err != error.InvalidProgram) return err;
        try c.d.recordCurrent();
    }

    fn unwindFailed(c: *Check, f: *Function) Error!void {
        const err_ty = try c.poison();
        while (c.stack.items.len > 0) {
            const g = c.stack.pop().?;
            g.done = true;
            if (g.sig.result().root().name.len == 0) g.sig.result().root().link = err_ty;
            if (g == f) break;
        }
        f.done = true;
        if (f.sig.result().root().name.len == 0) f.sig.result().root().link = err_ty;
    }

    fn target(c: *Check, id: Target) *Function {
        return c.scopes[id.mod].values.get(id.name).?.target.?;
    }

    // Reused modules keep their saved facts; only collect the others.
    fn lintSkip(c: *Check, mod: usize) bool {
        if (!std.mem.startsWith(u8, c.mods[mod].path, "src/")) return true;
        return if (c.reuse) |mask| mask[mod] else false;
    }

    fn lintFacts(c: *Check, facts: *LintFacts, functions: []const *Function) Error!void {
        for (c.lint_discards.items) |item| {
            if (c.lintSkip(item.f.mod)) continue;
            if (eq(item.ty.root().name, "Result")) {
                try facts.discarded.append(c.a, .{ .loc = item.loc, .result = true });
                continue;
            }
            // Pipes and field selections wrap the call in a block.
            var value = item.value;
            while (value.data == .block and value.data.block.len > 0) value = value.data.block[value.data.block.len - 1].value;
            if (value.data != .call) continue;
            const use = item.f.uses.get(value) orelse continue;
            const g = use.target orelse continue;
            const path = c.mods[g.mod].path;
            const update: Str = if (eq(path, "<flint/array>") and eq(g.decl.name, "set_or_keep"))
                "array.set_or_keep"
            else if (eq(path, "<flint/dict>") and eq(g.decl.name, "insert"))
                "dict.insert"
            else
                continue;
            try facts.discarded.append(c.a, .{ .loc = item.loc, .result = false, .update = update });
        }
        matches: for (c.lint_matches.items) |item| {
            if (c.lintSkip(item.f.mod)) continue;
            const x = item.match.data.match;
            if (x.arms.len < 2) continue;
            const last = x.arms[x.arms.len - 1];
            if (last.pattern.data != .name or !eq(last.pattern.data.name, "_") or lintGuarded(last.body)) continue;
            if (last.body.data == .call and eq(last.body.data.call.name, "assert$")) continue;
            const data = c.data.get(item.ty.root().name) orelse continue;
            const own_module = data.mod == item.f.mod;
            if (data.decl.alias != null or data.decl.is_opaque or m.nativeHandle(c.mods[data.mod].path, data.decl.name)) continue;
            if (!own_module and !data.decl.constructorsPublic()) continue;
            var remaining: ?m.Variant = null;
            var count: usize = 0;
            for (data.decl.variants) |v| {
                var covered = false;
                for (x.arms[0 .. x.arms.len - 1]) |arm| {
                    if (lintGuarded(arm.body)) continue :matches;
                    var pat = arm.pattern;
                    while (pat.data == .constructor and eq(pat.data.constructor.name, "Alias$")) pat = pat.data.constructor.args[0];
                    const name: Str = switch (pat.data) {
                        .name => |n| n,
                        .constructor => |k| k.name,
                        else => continue,
                    };
                    if (!eq(tagName(name) orelse continue, v.name)) continue;
                    const args: []const m.Pattern = if (pat.data == .constructor) pat.data.constructor.args else &.{};
                    for (args) |arg| {
                        if (arg.data != .name or constructor(arg.data.name)) continue :matches;
                    }
                    covered = true;
                }
                if (covered) continue;
                count += 1;
                remaining = v;
            }
            if (count != 1 or remaining == null) continue;
            try facts.wildcards.append(c.a, .{ .loc = last.pattern.loc, .type_name = data.decl.name, .constructor = remaining.?.name, .fields = remaining.?.fields.len });
        }
        for (functions) |f| {
            if (c.lintSkip(f.mod) or f.decl.constant) continue;
            var missing = f.decl.result == null;
            for (f.decl.params) |p| missing = missing or p.ty == null;
            if (!missing) continue;
            var names: Spelling = .{ .c = c, .mod = f.mod };
            try names.reserve(f.sig);
            var params: List(LintFacts.Param) = .empty;
            for (f.decl.params, 0..) |p, i| if (p.ty == null)
                try params.append(c.a, .{ .loc = p.loc, .ty = try names.spell(f.sig.root().args[i], 0) });
            const result = if (f.decl.result == null) try names.spell(f.sig.root().result(), 0) else null;
            try facts.signatures.append(c.a, .{ .loc = f.decl.loc, .params = params.items, .result = result });
        }
    }

    fn ty(c: *Check, name: Str, args: []const Ty) !Ty {
        const t = try c.a.create(Type);
        t.* = .{ .name = name, .args = try c.a.dupe(Ty, args) };
        return t;
    }
    fn atom(c: *Check, name: Str) !Ty {
        return c.ty(name, &.{});
    }
    fn unifyInner(loc: Loc, x: Ty, y: Ty) UnifyOutcome {
        const u = x.root();
        const v = y.root();
        if (u == v) return .ok;
        if (eq(u.name, "<error>") or eq(v.name, "<error>")) return .ok;
        if (u.name.len == 0) {
            if (v.contains(u)) return .infinite;
            u.link = v;
            u.fixed_at = loc;
            return .ok;
        }
        if (v.name.len == 0) return unifyInner(loc, v, u);
        if (u.rigid or v.rigid) return .rigid;
        if (eq(u.name, "fn") and eq(v.name, "fn") and u.args.len != v.args.len) return .arity;
        if (!eq(u.name, v.name) or u.args.len != v.args.len) return .mismatch;
        for (u.args, v.args) |l, r| {
            const outcome = unifyInner(loc, l, r);
            if (outcome != .ok) return outcome;
        }
        return .ok;
    }
    fn unify(c: *Check, loc: Loc, x: Ty, y: Ty) Error!void {
        return c.unifyWith(loc, x, y, .plain);
    }
    fn unifyWith(c: *Check, loc: Loc, x: Ty, y: Ty, why: Expectation) Error!void {
        const outcome = unifyInner(loc, x, y);
        if (outcome == .ok) return;
        if (outcome == .infinite) return c.d.fail(loc, "infinite type (polymorphic recursion is unsupported)", .{});
        var formatter = TypeFormatter{ .a = c.a };
        try formatter.collectRigid(x);
        try formatter.collectRigid(y);
        const exp = try formatter.format(x);
        const act = try formatter.format(y);
        const phrase = try expectationPhrase(c.a, why);
        return switch (outcome) {
            .ok, .infinite => unreachable,
            .rigid => c.d.fail(loc, "type mismatch{s}: expected {s}, got {s} (rigid type variable)", .{ phrase, exp, act }),
            .arity => blk: {
                const u = x.root();
                const v = y.root();
                if (eq(u.name, "fn") and eq(v.name, "fn")) {
                    break :blk c.d.fail(loc, "type mismatch{s}: expected {s} (arity {d}), got {s} (arity {d})", .{ phrase, exp, u.args.len - 1, act, v.args.len - 1 });
                }
                break :blk c.d.fail(loc, "type mismatch{s}: expected {s}, got {s} (different arity)", .{ phrase, exp, act });
            },
            .mismatch => c.d.fail(loc, "type mismatch{s}: expected {s}, got {s}", .{ phrase, exp, act }),
        };
    }
    // During inference, copy only the quantified variables. During emission
    // the signature fixes them; an unobserved variable can use Nil as witness.
    fn substitute(c: *Check, t: Ty, sub: *Sub, concrete: bool) Error!Ty {
        const r = t.root();
        if (r.args.len == 0 and !r.variable()) return r;
        if (r.variable()) {
            const slot = try sub.getOrPut(c.a, r);
            if (!slot.found_existing) slot.value_ptr.* = try c.atom(if (concrete) "Nil" else "");
            return slot.value_ptr.*;
        }
        const args = try c.a.alloc(Ty, r.args.len);
        for (args, r.args) |*arg, v| arg.* = try c.substitute(v, sub, concrete);
        return c.ty(r.name, args);
    }
    const Resolved = struct { mod: ?usize, name: Str, path: Str };
    fn suggestAlias(c: *Check, mod: usize, alias: Str) !Str {
        for (c.mods, 0..) |other, i| {
            if (i == mod or eq(other.name, "flint/builtin")) continue;
            if (eq(diag.moduleBasename(other.name), alias)) {
                return fmt(c.a, "Add 'import {s}' to use '{s}'.", .{ other.name, alias });
            }
        }
        if (diag.stdModuleForAlias(alias)) |std_mod| {
            return fmt(c.a, "Add 'import {s}' to use '{s}'.", .{ std_mod, alias });
        }
        var best = diag.BestMatch.init(alias);
        for (c.mods[mod].imports) |imp| if (imp.qualifier()) |q| best.consider(q);
        for (c.mods, 0..) |other, i| {
            if (i == mod or eq(other.name, "flint/builtin")) continue;
            best.consider(diag.moduleBasename(other.name));
        }
        for (diag.std_modules) |std_mod| best.consider(diag.moduleBasename(std_mod));
        const suggestion = best.result() orelse return "";
        for (c.mods[mod].imports) |imp| if (imp.qualifier()) |q| if (eq(q, suggestion)) {
            return fmt(c.a, "Did you mean '{s}'?", .{suggestion});
        };
        for (c.mods, 0..) |other, i| {
            if (i == mod or eq(other.name, "flint/builtin")) continue;
            if (eq(diag.moduleBasename(other.name), suggestion)) {
                return fmt(c.a, "Did you mean '{s}' (from 'import {s}')?", .{ suggestion, other.name });
            }
        }
        if (diag.stdModuleForAlias(suggestion)) |std_mod| {
            return fmt(c.a, "Did you mean '{s}' (from 'import {s}')?", .{ suggestion, std_mod });
        }
        return fmt(c.a, "Did you mean '{s}'?", .{suggestion});
    }
    fn privateTypeHint(c: *Check, data: Data) !Str {
        const mod_name = c.mods[data.mod].name;
        if (data.decl.public and (data.decl.is_opaque or m.nativeHandle(c.mods[data.mod].path, data.decl.name))) {
            return fmt(c.a, "'{s}' is declared 'pub opaque type' in '{s}', so its constructors and fields cannot be used outside '{s}'.", .{ data.decl.name, mod_name, mod_name });
        }
        return fmt(c.a, "'{s}' is private to module '{s}'. Mark it 'pub type' in '{s}' to export it.", .{ data.decl.name, mod_name, mod_name });
    }
    fn privateValueHint(c: *Check, target_mod: usize, member_name: Str) !Str {
        const mod_name = c.mods[target_mod].name;
        for (c.mods[target_mod].types) |t| {
            for (t.variants) |v| if (eq(v.name, member_name)) {
                if (t.public and (t.is_opaque or m.nativeHandle(c.mods[target_mod].path, t.name))) {
                    return fmt(c.a, "'{s}' is declared 'pub opaque type' in '{s}', so its constructors and fields cannot be used outside '{s}'.", .{ t.name, mod_name, mod_name });
                }
                return fmt(c.a, "'{s}' is private to module '{s}'. Mark it 'pub type' in '{s}' to export it.", .{ t.name, mod_name, mod_name });
            };
        }
        return fmt(c.a, "'{s}' is private to module '{s}'. Mark it 'pub' in '{s}' to export it.", .{ member_name, mod_name, mod_name });
    }
    fn suggestType(c: *Check, mod: usize, raw_name: Str, q: Resolved) !Str {
        if (std.mem.findScalar(u8, raw_name, '.')) |dot| {
            const target_mod = q.mod orelse return "";
            const prefix = if (std.mem.startsWith(u8, raw_name, "0:")) raw_name[2 .. dot + 1] else raw_name[0 .. dot + 1];
            var best = diag.BestMatch.init(q.name);
            for (c.mods[target_mod].types) |t| if (target_mod == mod or t.public) best.consider(t.name);
            if (best.result()) |suggestion| return fmt(c.a, "Did you mean '{s}{s}'?", .{ prefix, suggestion });
            return "";
        }
        var imported_alias: Str = "";
        var imported_mod: Str = "";
        for (c.mods[mod].imports) |imp| {
            const alias = imp.qualifier() orelse continue;
            for (c.mods) |other| if (eq(other.name, imp.name)) {
                for (other.types) |t| if (t.public and eq(t.name, raw_name)) {
                    if (imported_alias.len == 0 or std.mem.order(u8, alias, imported_alias) == .lt) {
                        imported_alias = alias;
                        imported_mod = imp.name;
                    }
                };
            };
        }
        if (imported_alias.len != 0) {
            return fmt(c.a, "Use '{s}.{s}', or import it with 'import {s}.{{type {s}}}'.", .{ imported_alias, raw_name, imported_mod, raw_name });
        }
        var best = diag.BestMatch.init(raw_name);
        for ([_]Str{ "Int", "Float", "String", "Bool", "Nil", "List", "Result", "BitArray", "UtfCodepoint" }) |b| best.consider(b);
        for (c.mods[mod].types) |t| best.consider(t.name);
        for (c.mods[mod].imports) |imp| for (imp.members) |item| if (item.is_type) best.consider(item.alias);
        if (best.result()) |suggestion| return fmt(c.a, "Did you mean '{s}'?", .{suggestion});
        var unimported_mod: Str = "";
        var unimported_count: usize = 0;
        for (c.mods, 0..) |other, i| {
            if (i == mod or eq(other.name, "flint/builtin")) continue;
            for (other.types) |t| if (t.public and eq(t.name, raw_name)) {
                unimported_count += 1;
                if (unimported_mod.len == 0 or std.mem.order(u8, other.name, unimported_mod) == .lt) unimported_mod = other.name;
            };
        }
        if (unimported_count == 1) {
            return fmt(c.a, "'{s}' is defined in '{s}'. Add 'import {s}.{{type {s}}}' to use it.", .{ raw_name, unimported_mod, unimported_mod, raw_name });
        }
        if (unimported_count == 0) if (diag.stdModuleForType(raw_name)) |std_mod| {
            return fmt(c.a, "'{s}' is defined in '{s}'. Add 'import {s}.{{type {s}}}' to use it.", .{ raw_name, std_mod, std_mod, raw_name });
        };
        return "";
    }
    fn suggestValue(c: *Check, mod: usize, raw_name: Str, q: Resolved, locals: []const Binding) !Str {
        if (std.mem.findScalar(u8, raw_name, '.')) |dot| {
            const target_mod = q.mod orelse return "";
            const prefix = if (std.mem.startsWith(u8, raw_name, "0:")) raw_name[2 .. dot + 1] else raw_name[0 .. dot + 1];
            var best = diag.BestMatch.init(q.name);
            var it = c.scopes[target_mod].values.iterator();
            while (it.next()) |entry| {
                if (target_mod == mod or entry.value_ptr.public) best.consider(entry.key_ptr.*);
            }
            if (best.result()) |suggestion| return fmt(c.a, "Did you mean '{s}{s}'?", .{ prefix, suggestion });
            return "";
        }
        var imported_alias: Str = "";
        var imported_mod: Str = "";
        for (c.mods[mod].imports) |imp| {
            const alias = imp.qualifier() orelse continue;
            for (c.mods, 0..) |other, i| if (eq(other.name, imp.name)) {
                if (c.scopes[i].values.get(raw_name)) |decl| if (decl.public) {
                    if (imported_alias.len == 0 or std.mem.order(u8, alias, imported_alias) == .lt) {
                        imported_alias = alias;
                        imported_mod = imp.name;
                    }
                };
            };
        }
        if (imported_alias.len != 0) {
            return fmt(c.a, "Use '{s}.{s}', or import it with 'import {s}.{{{s}}}'.", .{ imported_alias, raw_name, imported_mod, raw_name });
        }
        var best = diag.BestMatch.init(raw_name);
        for ([_]Str{ "True", "False", "Nil", "Ok", "Error" }) |b| best.consider(b);
        for (locals) |local| best.consider(local.name);
        var it = c.scopes[mod].values.keyIterator();
        while (it.next()) |k| best.consider(k.*);
        for (c.mods[mod].imports) |imp| for (imp.members) |item| if (!item.is_type) best.consider(item.alias);
        if (best.result()) |suggestion| return fmt(c.a, "Did you mean '{s}'?", .{suggestion});
        var unimported_mod: Str = "";
        var unimported_count: usize = 0;
        for (c.mods, 0..) |other, i| {
            if (i == mod or eq(other.name, "flint/builtin")) continue;
            if (c.scopes[i].values.get(raw_name)) |decl| if (decl.public) {
                unimported_count += 1;
                if (unimported_mod.len == 0 or std.mem.order(u8, other.name, unimported_mod) == .lt) unimported_mod = other.name;
            };
        }
        if (unimported_count == 1) {
            return fmt(c.a, "'{s}' is defined in '{s}'. Add 'import {s}.{{{s}}}' to use it.", .{ raw_name, unimported_mod, unimported_mod, raw_name });
        }
        if (unimported_count == 0) if (diag.stdModuleForValue(raw_name)) |std_mod| {
            return fmt(c.a, "'{s}' is defined in '{s}'. Add 'import {s}.{{{s}}}' to use it.", .{ raw_name, std_mod, std_mod, raw_name });
        };
        return "";
    }
    fn resolve(c: *Check, mod: usize, loc: Loc, name: Str) !Resolved {
        if (c.resolved(mod, name)) |res| return res;
        const alias = name[0..std.mem.findScalar(u8, name, '.').?];
        return c.d.failWith(loc, "", try c.suggestAlias(mod, alias), "unknown module '{s}'", .{alias});
    }
    fn resolved(c: *Check, mod: usize, name: Str) ?Resolved {
        const dot = std.mem.findScalar(u8, name, '.') orelse return .{ .mod = mod, .name = name, .path = c.mods[mod].name };
        if (std.mem.startsWith(u8, name, "0:")) {
            const path = name[2..dot];
            for (c.mods, 0..) |other, i| if (eq(other.name, path)) return .{ .mod = i, .name = name[dot + 1 ..], .path = path };
            return .{ .mod = null, .name = name[dot + 1 ..], .path = path };
        }
        for (c.mods[mod].imports) |imp| if (eq(imp.qualifier() orelse continue, name[0..dot])) {
            for (c.mods, 0..) |other, i| if (eq(other.name, imp.name)) return .{ .mod = i, .name = name[dot + 1 ..], .path = imp.name };
            return .{ .mod = null, .name = name[dot + 1 ..], .path = imp.name };
        };
        return null;
    }
    fn annotation(c: *Check, mod: usize, f: ?*Function, params: []const Ty, r: m.TypeRef) Error!Ty {
        if (r.name[0] == '_' and r.args.len == 0 and f != null) {
            // A hole is fresh per token, even when alias substitution repeats it.
            const slot = try f.?.holes.getOrPut(c.a, r.name.ptr);
            if (!slot.found_existing) slot.value_ptr.* = try c.atom("");
            return slot.value_ptr.*;
        }
        const kind = collection(r.name);
        if (kind == .Trie and !trusted(c.mods[mod].path)) return c.d.fail(r.loc, "private type 'Trie'", .{});
        var name = r.name;
        const tuple = tupleArity(r.name);
        if (eq(r.name, "fn") or eq(r.name, "Result") or kind != null or tuple != null) {
            const arity: usize = if (kind) |k| k.arity() else tuple orelse 2;
            if (if (eq(r.name, "fn")) r.args.len == 0 else r.args.len != arity) return c.d.fail(r.loc, "wrong number of type arguments for {s}", .{r.name});
        } else if (std.ascii.isLower(r.name[0]) and std.mem.findScalar(u8, r.name, '.') == null) {
            if (r.args.len != 0) return c.d.fail(r.loc, "'{s}' takes no type arguments", .{r.name});
            for (params) |param| if (eq(param.name, r.name)) return param;
            const owner = f orelse return c.d.fail(r.loc, "unbound type variable '{s}'", .{r.name});
            const slot = try owner.vars.getOrPut(c.a, r.name);
            if (!slot.found_existing) {
                slot.value_ptr.* = try c.atom(r.name);
                slot.value_ptr.*.rigid = true;
            }
            return slot.value_ptr.*;
        } else {
            if (m.primitive(r.name) != null) {
                if (r.args.len != 0) return c.d.fail(r.loc, "'{s}' takes no type arguments", .{r.name});
                return c.atom(r.name);
            }
            const q = try c.resolve(mod, r.loc, r.name);
            name = try fmt(c.a, "0:{s}.{s}", .{ q.path, q.name });
            const data = c.data.get(name) orelse return c.d.failWith(r.loc, "", try c.suggestType(mod, r.name, q), "unknown type '{s}'", .{r.name});
            if (data.mod != mod and !data.decl.public and !std.mem.startsWith(u8, r.name, "0:")) return c.d.failWith(r.loc, "", try c.privateTypeHint(data), "private type '{s}'", .{r.name});
            if (data.scheme.args.len != r.args.len) return c.d.fail(r.loc, "wrong number of type arguments for {s}: expected {d}, got {d}", .{ r.name, data.scheme.args.len, r.args.len });
        }
        const args = try c.a.alloc(Ty, r.args.len);
        for (r.args, args) |arg, *t| t.* = try c.annotation(mod, f, params, arg);
        if (params.len != 0) if (c.data.get(name)) |data| {
            for (args, data.scheme.args) |arg, dest| for (params) |src| {
                if (arg.contains(src)) try c.edges.append(c.a, .{ .from = src, .to = dest, .grows = arg != src, .loc = r.loc });
            };
        };
        return c.ty(name, args);
    }
    fn signature(c: *Check, f: *Function, params: []const m.Param, res: ?m.TypeRef) !Ty {
        const args = try c.a.alloc(Ty, params.len + 1);
        for (args, 0..) |*t, i| {
            const annotation_ref = if (i == params.len) res else params[i].ty;
            t.* = if (annotation_ref) |r| (c.annotation(f.mod, f, &.{}, r) catch |err| blk: {
                try c.recordError(err);
                break :blk try c.poison();
            }) else try c.atom("");
        }
        return c.ty("fn", args);
    }
    fn builtin(c: *Check, loc: Loc, path: Str, n: Str) !Ty {
        const int = try c.atom("Int");
        const str = try c.atom("String");
        const nil = try c.atom("Nil");
        if (eq(path, "flint/io")) {
            if (eq(n, "read_line")) return c.ty("fn", &.{try c.ty("Result", &.{ str, str })});
            if (eq(n, "println_int")) return c.ty("fn", &.{ int, nil });
            if (eq(n, "println") or eq(n, "print") or eq(n, "print_error") or eq(n, "println_error")) return c.ty("fn", &.{ str, nil });
            var best = diag.BestMatch.init(n);
            for ([_]Str{ "print", "println", "println_int", "print_error", "println_error", "read_line" }) |b| best.consider(b);
            const hint = if (best.result()) |suggestion| try fmt(c.a, "Did you mean 'io.{s}'?", .{suggestion}) else "";
            return c.d.failWith(loc, "", hint, "unknown function '{s}.{s}'", .{ path, n });
        }
        return c.d.fail(loc, "unknown function '{s}.{s}'", .{ path, n });
    }
    // DESIGN §§15–16: use the same scheme for fresh constructor uses and
    // concrete fields.
    fn ctorSig(c: *Check, name: Str, t: Ty) !Ty {
        if (tupleArity(name) != null) return c.ty("fn", try std.mem.concat(c.a, Ty, &.{ t.args, &.{t} }));
        const k = t.args[0];
        if (eq(name, "Cons")) return c.ty("fn", &.{ k, t, t });
        if (eq(name, "DictRoot")) return c.ty("fn", &.{ try c.ty("Trie", t.args), t });
        if (eq(name, "Branch")) {
            const bitmap = try c.atom("Int");
            return c.ty("fn", &.{ bitmap, bitmap, bitmap, t });
        }
        if (eq(name, "Entry")) return c.ty("fn", &.{ try c.atom("Int"), k, t.args[1], t, t });
        if (eq(name, "SetRoot")) return c.ty("fn", &.{ try c.ty("Dict", &.{ k, try c.atom("Bool") }), t });
        return c.ty("fn", &.{t}); // Nil, Empty or the opaque array box.
    }
    fn lookup(c: *Check, f: *Function, loc: Loc, name: Str, locals: []const Binding) Error!Use {
        if (eq(name, "concat$")) {
            const string = try c.atom("String");
            return .{ .sig = try c.ty("fn", &.{ string, string, string }) };
        }
        // Match only unqualified names in the caller's lexical module. Never
        // install these constructors in scopes visible through imports.
        const kind = collectionCtor(c.mods[f.mod].path, name);
        const tuple = tupleArity(name);
        if (kind != null or tuple != null) {
            const args = try c.a.alloc(Ty, if (kind) |k| k.arity() else tuple.?);
            for (args) |*arg| arg.* = try c.atom("");
            const t = try c.ty(if (kind) |k| @tagName(k) else name, args);
            return .{ .sig = try c.ctorSig(variantName(name), t), .generic_ctor = true };
        }
        if (eq(name, "Ok") or eq(name, "Error")) {
            const res = try c.ty("Result", &.{ try c.atom(""), try c.atom("") });
            return .{ .sig = try c.ty("fn", &.{ res.args[@intFromBool(eq(name, "Error"))], res }) };
        }
        if (eq(name, "True") or eq(name, "False") or eq(name, "Nil")) return .{ .sig = try c.ty("fn", &.{try c.atom(if (eq(name, "Nil")) "Nil" else "Bool")}) };
        const q = try c.resolve(f.mod, loc, name);
        const i = q.mod orelse return .{ .sig = try c.builtin(loc, q.path, q.name), .prints_int = eq(q.name, "println_int") };
        const decl = c.scopes[i].values.get(q.name) orelse return c.d.failWith(loc, "", try c.suggestValue(f.mod, name, q, locals), "unknown name '{s}'", .{name});
        // src/task_await.zig names the private await primitives directly.
        const internal = std.mem.startsWith(u8, name, m.bit_prefix) or std.mem.startsWith(u8, name, "0:flint/task.");
        if (i != f.mod and !decl.public and !internal) return c.d.failWith(loc, "", try c.privateValueHint(i, q.name), "private declaration '{s}'", .{name});
        const g = decl.target orelse {
            if (decl.sig.result().args.len == 0) return .{ .sig = decl.sig };
            // Freshen the entire scheme together, including phantom arguments
            // that appear only in the result (Damas and Milner, 1982).
            var sub: Sub = .empty;
            return .{ .sig = try c.substitute(decl.sig, &sub, false), .generic_ctor = true };
        };
        if (f.save != null and g.polymorphic) {
            // A local edge can share provisional variables with this body.
            // Imported groups cannot recurse back across the import DAG.
            if (g.mod == f.mod) f.save = null else try f.demands.append(c.a, .{ .target = g.id(), .depth = c.inference_depth });
        }
        const fresh = g.index == 0;
        const constant_edge = f.decl.constant and g.decl.constant;
        if (constant_edge and !fresh and !g.done) return c.d.fail(loc, "cyclic constant '{s}'", .{name});
        // A fully concrete signature has no variables to generalize. Check
        // its body in lower's outer loop rather than growing the stack for
        // every edge of an annotated caller-first chain.
        if (fresh and !g.sig.generic() and (!constant_edge or g.cached != null)) return .{ .sig = g.sig, .target = g };
        if (fresh) c.infer(g) catch |err| {
            try c.recordError(err);
            try c.unwindFailed(g);
        };
        if (!g.done) {
            f.low = @min(f.low, if (fresh) g.low else g.index);
            return .{ .sig = g.sig, .target = g };
        }
        var sub: Sub = .empty;
        return .{ .sig = try c.substitute(g.sig, &sub, false), .target = g };
    }
    // Tarjan's lowlink rule: a back edge sees the provisional monomorphic
    // signature. Pop (and generalize) the entire group at its oldest member.
    fn infer(c: *Check, f: *Function) Error!void {
        if (f.cached) |plan| {
            // Preserve the traversal order and the depth bound of lookup,
            // even if a changed earlier caller no longer visits this group.
            std.debug.assert(c.inference_depth == 0);
            for (plan.demands) |demand| {
                const g = c.target(demand.target);
                if (g.index != 0) continue;
                c.inference_depth = demand.depth;
                defer c.inference_depth = 0;
                c.infer(g) catch |err| {
                    try c.recordError(err);
                    try c.unwindFailed(g);
                };
            }
            f.done = true;
            return;
        }
        if (f.decl.body.data == .block and f.decl.body.data.block.len == 0) {
            const path = c.mods[f.mod].path;
            const name = f.decl.name;
            const external = eq(path, "<clang>") or eq(path, "<flint/task>") or
            m.actorPrimitive(path, name) or m.supervisorPrimitive(path, name) or
            ((eq(path, "<flint/channel>") or eq(path, "<flint/select>")) and std.mem.startsWith(u8, name, "chan_")) or
            (eq(path, "<flint/list>") and (eq(name, "restore") or eq(name, "list_push"))) or
            (eq(path, "<flint/dict>") and (eq(name, "hash") or std.mem.startsWith(u8, name, "champ_"))) or
            m.runtimeModule(path) != null or
            (eq(path, "<flint/array>") and std.mem.startsWith(u8, name, "array_"));
            if (!external) return c.d.fail(f.decl.loc, "expected a final expression", .{});
            f.done = true;
            return;
        }
        const before_issues = c.d.issues.items.len;
        c.serial += 1;
        f.index = c.serial;
        f.low = f.index;
        try c.stack.append(c.a, f);
        var b = Body{ .c = c, .f = f };
        try b.params(f.decl.params, f.sig);
        const actual = b.expr(f.decl.body) catch |err| blk: {
            try c.recordError(err);
            break :blk try c.poison();
        };
        var last = f.decl.body;
        while (last.data == .block and last.data.block.len > 0) last = last.data.block[last.data.block.len - 1].value;
        c.unifyWith(last.loc, f.sig.result(), actual, .{ .return_type = f.decl.name }) catch |err| {
            try c.recordError(err);
        };
        if (c.d.issues.items.len > before_issues and f.sig.result().root().name.len == 0) {
            f.sig.result().root().link = try c.poison();
        }
        // A diverging entry point still needs a concrete, unmangled main.
        if (f.sig.result().root().name.len == 0 and eq(f.decl.name, "main") and eq(c.mods[f.mod].name, "main"))
            c.unifyWith(last.loc, f.sig.result(), try c.atom("Nil"), .{ .return_type = f.decl.name }) catch |err| {
                try c.recordError(err);
            };
        if (f.index == f.low) while (true) {
            const g = c.stack.pop().?;
            g.done = true;
            if (g == f) break;
        };
    }
    // DESIGN §18: inspect concrete arguments before Array erases its
    // element type. Visit each declaration once, but check the arguments
    // of every use, so Pair(Box(Int), Box(Statement)) cannot hide a handle.
    fn transferable(c: *Check, loc: Loc, t: Ty, seen: *std.StringHashMapUnmanaged(void)) Error!void {
        for ([_]Str{ "fn", "0:flint/task.Scope", "0:flint/task.Handle" }) |unsafe| {
            if (eq(t.name, unsafe)) return c.d.fail(loc, "worker data must be shareable; found {s}", .{t.displayName()});
        }
        for (t.args) |arg| try c.transferable(loc, arg, seen);
        const data = c.data.get(t.name) orelse return;
        // DESIGN §15: a scoped handle is valid only on its provider's stack.
        if (data.decl.scoped) return c.d.fail(loc, "worker data must be shareable; found {s}", .{t.displayName()});
        if ((try seen.getOrPut(c.a, t.name)).found_existing) return;
        for (data.decl.variants) |v| {
            const fields = c.scopes[data.mod].values.get(v.name).?.sig.args;
            for (fields[0..v.fields.len]) |field| try c.transferable(loc, field, seen);
        }
    }
    fn instance(c: *Check, f: *Function, sig: Ty, loc: Loc) !Str {
        // Concrete targets are already in the initial work list.
        if (c.events) |events| if (f.polymorphic) try events.append(c.a, .{ .call = .{ .target = f.id(), .sig = sig, .loc = loc } });
        for (f.instances.items) |inst| if (inst.sig.same(sig)) return inst.name;
        const entry = f.instances.items.len == 0 and eq(f.decl.name, "main") and eq(c.mods[f.mod].name, "main");
        const name = if (!entry and f.sig.generic()) try fmt(c.a, "0spec{s}{s}", .{ try sig.identity(c.a), f.decl.name }) else f.decl.name;
        const inst = Instance{ .f = f, .sig = sig, .name = name, .caller = loc };
        try f.instances.append(c.a, inst);
        try c.work.append(c.a, inst);
        return name;
    }
    // src/structure.fl compares and hashes values that have fields.
    fn structure(c: *Check, f: *Function, loc: Loc, name: Str) !Str {
        const use = try c.lookup(f, loc, name, &.{});
        _ = try c.instance(use.target.?, use.sig, loc);
        return name;
    }
    fn family(c: *Check, loc: Loc, sig: Ty) !*Family {
        if (c.events) |events| try events.append(c.a, .{ .family = .{ .loc = loc, .sig = sig } });
        if (c.families.get(sig)) |fam| return fam;
        const fam = try c.a.create(Family);
        const id = try sig.identity(c.a);
        fam.* = .{ .sig = sig, .loc = loc, .name = try fmt(c.a, "Closure{s}", .{id}), .apply = try fmt(c.a, "apply{s}", .{id}) };
        try c.families.put(c.a, sig, fam);
        return fam;
    }
    // Intern before resolving fields: lists and tries refer back to their
    // own sum, and keys introduce closure families for both callbacks.
    fn collectionId(c: *Check, loc: Loc, t: Ty) Error!Str {
        const recording = c.events;
        if (recording) |events| try events.append(c.a, .{ .collection = .{ .loc = loc, .ty = t } });
        c.events = null;
        defer c.events = recording;
        if (c.collections.get(t)) |id| return id;
        const id = try t.identity(c.a);
        try c.collections.put(c.a, t, id);
        const names: []const Str = if (collection(t.name)) |kind| kind.variants() else &.{t.name};
        const variants = try c.a.alloc(m.Variant, names.len);
        for (names, variants) |name, *variant| {
            const sig = try c.ctorSig(name, t);
            const fields = try c.a.alloc(m.TypeRef, sig.args.len - 1);
            for (fields, 0..) |*field, j| field.* = try c.ref(loc, sig.args[j]);
            variant.* = .{ .loc = loc, .name = try fmt(c.a, "{s}{s}", .{ name, id }), .fields = fields };
        }
        try c.types.append(c.a, .{
            .loc = loc,
            .public = false,
            .name = try fmt(c.a, "{s}{s}", .{ t.name, id }),
            .variants = variants,
        });
        return id;
    }
    // DESIGN §13; see also go.dev/src/go/types/mono.go. Each edge passes a
    // parameter unchanged (weight zero) or under a type constructor (one).
    // A positive cycle grows without bound. Relaxing longest paths lets us
    // accept permutations and constant resets, even across mutual recursion.
    fn checkGrowth(c: *Check) !void {
        var depth: std.AutoHashMapUnmanaged(Ty, usize) = .empty;
        for (0..c.edges.items.len + 1) |pass| {
            var changed = false;
            for (c.edges.items) |edge| {
                const next = (depth.get(edge.from) orelse 0) + @as(usize, @intFromBool(edge.grows));
                if (next <= (depth.get(edge.to) orelse 0)) continue;
                if (pass == c.edges.items.len) return c.d.fail(edge.loc, "expanding recursive type involving '{s}'", .{edge.to.name});
                try depth.put(c.a, edge.to, next);
                changed = true;
            }
            if (!changed) break;
        }
    }
    fn dataSuffix(c: *Check, t: Ty) !Str {
        if (c.events) |events| try events.append(c.a, .{ .data = t });
        if (c.instances.get(t)) |old| return old.suffix;
        const suffix = try fmt(c.a, "${s}", .{try t.identity(c.a)});
        try c.instances.put(c.a, t, .{ .ty = t, .suffix = suffix });
        return suffix;
    }
    fn emitData(c: *Check, inst: DataInstance) !void {
        const data = c.data.get(inst.ty.name).?;
        const scope = &c.scopes[data.mod];
        var sub: Sub = .empty;
        try data.scheme.bind(c.a, &sub, inst.ty);
        var out = data.decl;
        out.params = &.{};
        const variants = try c.a.dupe(m.Variant, out.variants);
        out.variants = variants;
        if (inst.suffix.len != 0) out.name = try fmt(c.a, "{s}{s}", .{ out.name, inst.suffix });
        for (variants) |*v| {
            const sig = scope.values.get(v.name).?.sig;
            const fields = try c.a.alloc(m.TypeRef, v.fields.len);
            for (fields, v.fields, 0..) |*field, r, j| field.* = try c.ref(r.loc, try c.substitute(sig.args[j], &sub, true));
            if (inst.suffix.len != 0) v.name = try fmt(c.a, "{s}{s}", .{ v.name, inst.suffix });
            v.fields = fields;
        }
        try scope.types.append(c.a, out);
    }
    fn ctorRef(c: *Check, loc: Loc, name: Str, t: Ty) !Str {
        // Retain the caller's qualifier so sema still checks visibility.
        if (c.data.contains(t.name)) return fmt(c.a, "{s}{s}", .{ name, try c.dataSuffix(t) });
        return fmt(c.a, "0:0closures.{s}{s}", .{ variantName(name), try c.collectionId(loc, t) });
    }
    fn ref(c: *Check, loc: Loc, t: Ty) Error!m.TypeRef {
        if (t.args.len != 0 and c.data.contains(t.name)) return .{ .loc = loc, .name = try fmt(c.a, "{s}{s}", .{ t.name, try c.dataSuffix(t) }) };
        if (eq(t.name, "fn")) return .{ .loc = loc, .name = try fmt(c.a, "0:0closures.{s}", .{(try c.family(loc, t)).name}) };
        if (collection(t.name) != null or tupleArity(t.name) != null) return .{ .loc = loc, .name = try fmt(c.a, "0:0closures.{s}{s}", .{ t.name, try c.collectionId(loc, t) }) };
        const args = try c.a.alloc(m.TypeRef, t.args.len);
        for (t.args, args) |v, *r| r.* = try c.ref(loc, v);
        return .{ .name = t.name, .loc = loc, .args = args };
    }
    fn node(c: *Check, loc: Loc, data: @FieldType(m.Expr, "data")) !Expr {
        const e = try c.a.create(m.Expr);
        e.* = .{ .loc = loc, .data = data };
        return e;
    }
};

// Encode before defunctionalization and layout mangling erase source names.
// Only sums introduce recursion frames; a tuple or list is transparent to R.
const EchoSum = struct { ty: Ty, start: usize, parent: ?*const EchoSum };

fn schema(c: *Check, t: Ty, equality: ?m.Loc) Error!Str {
    // A small declaration DAG can expand to an exponential tree. Never
    // pass a partial schema to the runtime if we hit the size limit.
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    writeSchema(c, &w, t, null, 0, equality) catch |err| switch (err) {
        error.WriteFailed => return if (equality) |loc| c.d.fail(loc, "equality schema too large", .{}) else "X",
        else => |e| return e,
    };
    return c.a.dupe(u8, w.buffered());
}

fn writeSchema(c: *Check, w: *std.Io.Writer, t: Ty, parent: ?*const EchoSum, depth: usize, equality: ?m.Loc) (Error || std.Io.Writer.Error)!void {
    if (depth >= 64) return if (equality) |loc| c.d.fail(loc, "equality schema too deep", .{}) else w.writeByte('X');
    if (eq(t.name, "Int")) return w.writeByte('I');
    if (eq(t.name, "Float")) return w.writeByte('G');
    if (eq(t.name, "Bool")) return w.writeByte('B');
    if (eq(t.name, "String")) return w.writeByte('S');
    if (eq(t.name, "Nil")) return w.writeByte('N');
    if (eq(t.name, "fn")) return if (equality) |loc| c.d.fail(loc, "equality is not defined for functions", .{}) else w.print("F{d};", .{t.args.len - 1});
    if (eq(t.name, "List")) {
        try w.writeByte('L');
        return writeSchema(c, w, t.args[0], parent, depth + 1, equality);
    }
    if (equality != null and (eq(t.name, "Dict") or eq(t.name, "Set"))) {
        try w.writeByte(if (eq(t.name, "Dict")) 'M' else 'U');
        for (t.args) |arg| try writeSchema(c, w, arg, parent, depth + 1, equality);
        return;
    }
    if (tupleArity(t.name) != null) {
        try w.writeByte('T');
        for (t.args) |field| try writeSchema(c, w, field, parent, depth + 1, equality);
        return w.writeByte(';');
    }
    var enclosing = parent;
    while (enclosing) |sum| {
        if (sum.ty.same(t)) return w.print("R{d};", .{sum.start});
        enclosing = sum.parent;
    }
    const sum = EchoSum{ .ty = t, .start = w.end, .parent = parent };
    if (eq(t.name, "Result")) {
        try w.writeAll("DOk(");
        try writeSchema(c, w, t.args[0], &sum, depth + 1, equality);
        try w.writeAll(")Error(");
        try writeSchema(c, w, t.args[1], &sum, depth + 1, equality);
        return w.writeAll(");");
    }
    const data = c.data.get(t.name) orelse return if (equality) |loc| c.d.fail(loc, "equality is not defined for {s}", .{t.displayName()}) else w.writeByte('X');
    const path = c.mods[data.mod].path;
    if (m.nativeHandle(path, data.decl.name) or data.decl.scoped) {
        if (eq(path, "<flint/bit_array>")) return w.writeByte('Q');
        if (equality) |loc| {
            if (eq(path, "<flint/bytes>")) return w.writeByte('Y');
            return c.d.fail(loc, "equality is not defined for {s}", .{t.displayName()});
        }
        return w.writeByte('X');
    }
    var sub: Sub = .empty;
    try data.scheme.bind(c.a, &sub, t);
    try w.writeByte('D');
    for (data.decl.variants) |v| {
        try w.writeAll(v.name);
        try w.writeByte('(');
        const sig = c.scopes[data.mod].values.get(v.name).?.sig;
        for (sig.args[0..v.fields.len], v.fields) |field, ref| {
            if (ref.label.len != 0) try w.print(":{s}:", .{ref.label});
            try writeSchema(c, w, try c.substitute(field, &sub, true), &sum, depth + 1, equality);
        }
        try w.writeByte(')');
    }
    try w.writeByte(';');
}

const Collection = enum {
    List,
    Dict,
    Trie,
    Set,
    Array,

    fn arity(kind: Collection) usize {
        return if (kind == .Dict or kind == .Trie) 2 else 1;
    }
    fn variants(kind: Collection) []const Str {
        return switch (kind) {
            .List => &.{ "Nil", "Cons" },
            .Dict => &.{"DictRoot"},
            .Trie => &.{ "Empty", "Branch", "Entry" },
            .Set => &.{"SetRoot"},
            .Array => &.{"ArrayBox"},
        };
    }
};
fn collection(name: Str) ?Collection {
    return std.meta.stringToEnum(Collection, name);
}
fn tupleArity(name: Str) ?usize {
    if (!std.mem.startsWith(u8, name, "Tuple$")) return null;
    return std.fmt.parseUnsigned(usize, name[6..], 10) catch null;
}
fn trusted(path: Str) bool {
    return eq(path, "<flint/dict>") or eq(path, "<flint/set>");
}
fn variantName(name: Str) Str {
    return if (std.mem.startsWith(u8, name, "List$")) name[5..] else name;
}
fn collectionCtor(path: Str, name: Str) ?Collection {
    if (eq(name, "List$Nil") or eq(name, "List$Cons")) return .List;
    if (trusted(path)) for ([_]Collection{ .Dict, .Trie, .Set }) |kind| {
        for (kind.variants()) |variant| if (eq(name, variant)) return kind;
    };
    return null;
}
fn constructor(name: Str) bool {
    return tagName(name) != null;
}

fn tagName(name: Str) ?Str {
    const n = if (std.mem.findScalarLast(u8, name, '.')) |dot| name[dot + 1 ..] else name;
    return if (std.ascii.isUpper(n[0])) n else null;
}

fn patternTag(p: m.Pattern) ?Str {
    return switch (p.data) {
        .name => |n| tagName(n),
        .constructor => |k| if (eq(k.name, "Alias$")) patternTag(k.args[0]) else tagName(k.name),
        else => null,
    };
}

fn lintGuarded(body: Expr) bool {
    return body.data == .block and body.data.block.len > 0 and eq(body.data.block[0].binding orelse "", "guard$");
}

// Write an inferred type the way the function's own module can spell it.
// Unannotated variables become fresh letters that avoid the rigid names.
const Spelling = struct {
    c: *Check,
    mod: usize,
    rigid: std.StringHashMapUnmanaged(void) = .empty,
    vars: std.AutoHashMapUnmanaged(Ty, Str) = .empty,
    next: u8 = 'a',

    fn reserve(s: *Spelling, ty: Ty) !void {
        const t = ty.root();
        if (t.rigid) try s.rigid.put(s.c.a, t.name, {});
        for (t.args) |arg| try s.reserve(arg);
    }

    fn spell(s: *Spelling, ty: Ty, depth: usize) Error!?Str {
        if (depth > 16) return null;
        const c = s.c;
        const t = ty.root();
        if (t.rigid) return t.name;
        if (t.name.len == 0) {
            if (s.vars.get(t)) |name| return name;
            while (s.next <= 'z' and s.rigid.contains(&[_]u8{s.next})) s.next += 1;
            if (s.next > 'z') return null;
            const name = try c.a.dupe(u8, &[_]u8{s.next});
            s.next += 1;
            try s.vars.put(c.a, t, name);
            return name;
        }
        var parts: List(Str) = .empty;
        for (t.args) |arg| try parts.append(c.a, try s.spell(arg, depth + 1) orelse return null);
        if (eq(t.name, "fn")) {
            const args = try std.mem.join(c.a, ", ", parts.items[0 .. parts.items.len - 1]);
            return try fmt(c.a, "fn({s}) -> {s}", .{ args, parts.items[parts.items.len - 1] });
        }
        const joined = try std.mem.join(c.a, ", ", parts.items);
        if (tupleArity(t.name) != null) return try fmt(c.a, "#({s})", .{joined});
        const name: Str = if (m.primitive(t.name) != null or eq(t.name, "Result") or (collection(t.name) != null and !eq(t.name, "Trie")))
            t.name
        else if (eq(t.name, "0:flint/bit_array.BitArray"))
            "BitArray"
        else if (std.mem.startsWith(u8, t.name, "0:")) blk: {
            const dot = std.mem.findScalarLast(u8, t.name, '.') orelse return null;
            const path = t.name[2..dot];
            const local = t.name[dot + 1 ..];
            if (eq(path, c.mods[s.mod].name)) break :blk local;
            for (c.mods[s.mod].imports) |imp| {
                if (!eq(imp.name, path)) continue;
                for (imp.members) |item| if (item.is_type and eq(item.name, local)) break :blk item.alias;
                if (imp.qualifier()) |q| break :blk try fmt(c.a, "{s}.{s}", .{ q, local });
            }
            return null;
        } else return null;
        if (parts.items.len == 0) return name;
        return try fmt(c.a, "{s}({s})", .{ name, joined });
    }
};

fn validGuard(e: Expr, constant: bool) bool {
    return switch (e.data) {
        .int, .float, .string, .name => true,
        .call => |x| blk: {
            if (x.labels.len != 0) return false; // Record update, after label ordering.
            if (std.mem.startsWith(u8, x.name, "access$")) {
                const receiver = x.args[0].data;
                return !constant and (receiver == .name or (receiver == .call and std.mem.startsWith(u8, receiver.call.name, "access$") and validGuard(x.args[0], false)));
            }
            // Constructor arguments use the constant grammar, not arbitrary guards.
            const concat = eq(x.name, "concat$");
            if (!concat and !constructor(x.name) and !std.mem.startsWith(u8, x.name, m.bit_prefix)) return false;
            for (x.args) |arg| if (!validGuard(arg, constant or !concat)) return false;
            break :blk true;
        },
        .neg => |x| (x.data == .int or x.data == .float) and x.loc.line == e.loc.line and x.loc.column == e.loc.column + 1,
        .binary => |x| !constant and validGuard(x.lhs, false) and validGuard(x.rhs, false),
        .block => |xs| !constant and xs.len == 1 and xs[0].binding == null and validGuard(xs[0].value, false),
        // Only logical operators put their patterns at the operator itself.
        .match => |x| !constant and x.arms.len == 2 and x.arms[0].pattern.loc.line == e.loc.line and
            x.arms[0].pattern.loc.column == e.loc.column and validGuard(x.value, false) and
            validGuard(x.arms[0].body, false) and validGuard(x.arms[1].body, false),
        else => false,
    };
}

// Facts describe the value on normal completion, not whether evaluation
// terminates. Never use them to skip effects or to execute a user function.
// Store the value at the binding site: replaying its syntax after shadowing
// could substitute a different variable with the same spelling.
const Fact = union(enum) {
    unknown,
    int: i64,
    range: Bounds,
    tag: Str,
    boolean: bool,
    string: Str,
    nonempty: bool,
    saved_subject: Expr,

    const Bounds = struct { lo: i64 = std.math.minInt(i64), hi: i64 = std.math.maxInt(i64) };
    fn bounds(f: Fact) ?Bounds {
        return switch (f) {
            .int => |n| .{ .lo = n, .hi = n },
            .range => |r| r,
            else => null,
        };
    }
    fn interval(lo: i128, hi: i128) Fact {
        const l = std.math.cast(i64, lo) orelse return .unknown;
        const h = std.math.cast(i64, hi) orelse return .unknown;
        return if (l == h) .{ .int = l } else .{ .range = .{ .lo = l, .hi = h } };
    }
    fn variant(name: Str) Fact {
        const tag = tagName(name) orelse return .unknown;
        if (std.mem.findScalar(u8, tag, '$') != null) return .unknown;
        return .{ .tag = tag };
    }

    fn binary(op: m.Operator, left: Fact, right: Fact) Fact {
        if (left == .range or right == .range) {
            const x = left.bounds() orelse return .unknown;
            const y = right.bounds() orelse return .unknown;
            const answer: bool = switch (op) {
                .lt => if (x.hi < y.lo) true else if (x.lo >= y.hi) false else return .unknown,
                .le => if (x.hi <= y.lo) true else if (x.lo > y.hi) false else return .unknown,
                .gt => return binary(.lt, right, left),
                .ge => return binary(.le, right, left),
                .eq, .ne => if (x.hi < y.lo or y.hi < x.lo) op == .ne else return .unknown,
                .add => return interval(@as(i128, x.lo) + y.lo, @as(i128, x.hi) + y.hi),
                .sub => return interval(@as(i128, x.lo) - y.hi, @as(i128, x.hi) - y.lo),
                else => return .unknown,
            };
            return .{ .boolean = answer };
        }
        if (op == .eq or op == .ne) {
            const same = switch (left) {
                .int => |x| if (right == .int) x == right.int else return .unknown,
                .boolean => |x| if (right == .boolean) x == right.boolean else return .unknown,
                .string => |x| if (right == .string) eq(x, right.string) else return .unknown,
                .tag => |x| if (right == .tag and !eq(x, right.tag)) false else return .unknown,
                .nonempty => |x| if (right == .nonempty and x != right.nonempty) false else return .unknown,
                else => return .unknown,
            };
            return .{ .boolean = same == (op == .eq) };
        }
        if (left != .int or right != .int) return .unknown;
        // Every i64 product fits i128. Narrow at *each* step, so an
        // intermediate overflow never turns into a bogus assertion error.
        const x: i128 = left.int;
        const y: i128 = right.int;
        const n: i128 = switch (op) {
            .lt => return .{ .boolean = x < y },
            .le => return .{ .boolean = x <= y },
            .gt => return .{ .boolean = x > y },
            .ge => return .{ .boolean = x >= y },
            .add => x + y,
            .sub => x - y,
            .mul => x * y,
            .div => if (y == 0) 0 else @divTrunc(x, y),
            .rem => if (y == 0) 0 else @rem(x, y),
            else => return .unknown,
        };
        return .{ .int = std.math.cast(i64, n) orelse return .unknown };
    }
};

const Body = struct {
    c: *Check,
    f: *Function,
    locals: List(Binding) = .empty,
    lambdas: List(Lambda) = .empty,
    fn bind(b: *Body, name: Str, t: Ty) !void {
        if (b.c.inferred) |types| try types.put(b.c.a, name.ptr, t);
        if (!eq(name, "_")) try b.locals.append(b.c.a, .{ .name = name, .ty = t });
    }
    fn params(b: *Body, ps: []const m.Param, sig: Ty) !void {
        for (ps, 0..) |p, i| try b.bind(p.name, sig.args[i]);
    }
    // Variant knowledge belongs to a lexical binding, not its unification
    // variable. Two values of the same type can have different tags.
    fn known(b: *Body, e: Expr) ?Str {
        switch (e.data) {
            .call => |x| return if (eq(x.name, "echo$")) b.known(x.args[0]) else tagName(x.name),
            .name => |name| {
                var i = b.locals.items.len;
                while (i > 0) {
                    i -= 1;
                    const v = b.locals.items[i];
                    if (eq(v.name, name)) return v.variant;
                }
                if (b.f.uses.get(e)) |use| if (use.target) |target| {
                    const body = target.decl.body;
                    if (target.decl.constant and body.data == .call) return tagName(body.data.call.name);
                };
                return tagName(name);
            },
            else => return null,
        }
    }

    fn fact(b: *Body, e: Expr) Fact {
        var fuel: usize = 128;
        var proof = Proof{ .c = b.c, .mod = b.f.mod, .locals = b.locals.items, .fuel = &fuel };
        return proof.eval(e);
    }

    // Read declarations directly: annotated callees can follow their callers
    // and cached bodies need not have a fresh table of resolved uses. A shared
    // budget bounds branching as well as recursive chains. A callee sees only
    // its parameters and its own preceding lets, never the caller's locals.
    const Proof = struct {
        const Slot = struct { name: Str, fact: Fact };
        c: *Check,
        mod: usize,
        locals: []const Binding = &.{},
        slots: []const Slot = &.{},
        fuel: *usize,
        parent: ?*const Proof = null,
        target: ?*Function = null,

        fn local(b: *const Proof, name: Str) ?Fact {
            var j = b.slots.len;
            while (j > 0) {
                j -= 1;
                if (eq(b.slots[j].name, name)) return b.slots[j].fact;
            }
            var i = b.locals.len;
            while (i > 0) {
                i -= 1;
                const v = b.locals[i];
                if (eq(v.name, name)) return if (v.fact == .unknown and v.variant != null) Fact.variant(v.variant.?) else v.fact;
            }
            return null;
        }

        fn helper(b: *Proof, name: Str, args: []const Expr, constant: bool) Fact {
            const q = b.c.resolved(b.mod, name) orelse return .unknown;
            const mod = q.mod orelse return .unknown;
            if (std.mem.startsWith(u8, q.path, "flint/")) return .unknown;
            const decl = b.c.scopes[mod].values.get(q.name) orelse return .unknown;
            const f = decl.target orelse return .unknown;
            if (f.decl.constant != constant or f.decl.params.len != args.len) return .unknown;
            var frame: ?*const Proof = b;
            var depth: usize = 0;
            while (frame) |p| : (frame = p.parent) {
                if (p.target == f or depth >= 16) return .unknown;
                depth += 1;
            }
            // Each argument or initializer costs at least one node.
            var slots: [128]Slot = undefined;
            if (args.len > slots.len) return .unknown;
            for (args, f.decl.params, 0..) |arg, param, i| {
                const value = b.eval(arg);
                if (value == .unknown) return .unknown;
                slots[i] = .{ .name = param.name, .fact = value };
            }
            var child = Proof{ .c = b.c, .mod = mod, .slots = slots[0..args.len], .fuel = b.fuel, .parent = b, .target = f };
            const body = f.decl.body;
            if (body.data != .block) return child.eval(body);
            for (body.data.block, 0..) |s, i| {
                const value = child.eval(s.value);
                if (value == .unknown or i + 1 == body.data.block.len) return value;
                const n = s.binding orelse return .unknown;
                if (child.slots.len == slots.len) return .unknown;
                slots[child.slots.len] = .{ .name = n, .fact = value };
                child.slots = slots[0 .. child.slots.len + 1];
            }
            return .unknown;
        }

        fn eval(b: *Proof, e: Expr) Fact {
            if (b.fuel.* == 0) return .unknown;
            b.fuel.* -= 1;
            switch (e.data) {
                .int => |n| return .{ .int = n },
                .string => |s| return .{ .string = s },
                .name => |name| {
                    if (eq(name, "True") or eq(name, "False")) return .{ .boolean = eq(name, "True") };
                    if (b.local(name)) |v| return v;
                    if (constructor(name)) return Fact.variant(name);
                    return b.helper(name, &.{}, true);
                },
                .call => |x| {
                    if (eq(x.name, "List$Nil")) return .{ .nonempty = false };
                    if (eq(x.name, "List$Cons")) return .{ .nonempty = true };
                    if (constructor(x.name)) return Fact.variant(x.name);
                    if (b.local(x.name) != null) return .unknown;
                    return b.helper(x.name, x.args, false);
                },
                .block => |xs| if (xs.len == 1 and xs[0].binding == null) return b.eval(xs[0].value),
                .neg => |x| return Fact.binary(.sub, .{ .int = 0 }, b.eval(x)),
                .binary => |x| {
                    const left = b.eval(x.lhs);
                    if (left != .unknown) return Fact.binary(x.op, left, b.eval(x.rhs));
                },
                .match => |x| {
                    // Only parser-generated logical operators put both patterns
                    // at the operator. Follow just the selected short-circuit arm.
                    if (x.arms.len != 2 or x.arms[0].pattern.loc.line != e.loc.line or
                        x.arms[0].pattern.loc.column != e.loc.column) return .unknown;
                    const cond = b.eval(x.value);
                    if (cond == .boolean) return b.eval(x.arms[@intFromBool(!cond.boolean)].body);
                },
                else => {},
            }
            return .unknown;
        }
    };

    // On the success path both sides of && hold. No individual operand
    // of || is guaranteed. Append refinements so leaving the block or arm
    // restores the previous bounds just like any other lexical binding.
    fn assume(b: *Body, e: Expr) Error!bool {
        if (e.data == .block and e.data.block.len == 1 and e.data.block[0].binding == null)
            return b.assume(e.data.block[0].value);
        if (e.data == .match) {
            const x = e.data.match;
            if (x.arms.len == 2 and x.arms[0].pattern.loc.line == e.loc.line and x.arms[0].pattern.loc.column == e.loc.column and
                x.arms[1].body.data == .name and eq(x.arms[1].body.data.name, "False"))
                return try b.assume(x.value) and try b.assume(x.arms[0].body);
        }
        const result = b.fact(e);
        if (result == .boolean) return result.boolean;
        if (e.data != .binary) return true;
        const x = e.data.binary;
        const rhs = b.fact(x.rhs);
        const reversed = rhs != .int;
        const subject = if (reversed) x.rhs else x.lhs;
        const limit = if (reversed) b.fact(x.lhs) else rhs;
        if (subject.data != .name or limit != .int) return true;
        const op = if (!reversed) x.op else switch (x.op) {
            .lt => m.Operator.gt,
            .gt => m.Operator.lt,
            .ge => m.Operator.le,
            .le => m.Operator.ge,
            else => x.op,
        };
        const name = subject.data.name;
        const ty = try b.find(name) orelse return true;
        const r = b.fact(subject).bounds() orelse Fact.Bounds{};
        const n: i128 = limit.int;
        var lo: i128 = r.lo;
        var hi: i128 = r.hi;
        switch (op) {
            .lt => hi = @min(hi, n - 1),
            .le => hi = @min(hi, n),
            .gt => lo = @max(lo, n + 1),
            .ge => lo = @max(lo, n),
            .eq => {
                lo = @max(lo, n);
                hi = @min(hi, n);
            },
            else => return true,
        }
        if (lo > hi) return false;
        try b.locals.append(b.c.a, .{ .name = name, .ty = ty, .fact = Fact.interval(lo, hi), .origin = e.loc });
        return true;
    }

    fn formatFact(a: std.mem.Allocator, f: Fact) Error!Str {
        return switch (f) {
            .int => |n| fmt(a, "{d}", .{n}),
            .range => |r| blk: {
                const lo_unbounded = r.lo == std.math.minInt(i64);
                const hi_unbounded = r.hi == std.math.maxInt(i64);
                if (lo_unbounded and !hi_unbounded) break :blk fmt(a, "<= {d}", .{r.hi});
                if (!lo_unbounded and hi_unbounded) break :blk fmt(a, ">= {d}", .{r.lo});
                break :blk fmt(a, "{d}..{d}", .{ r.lo, r.hi });
            },
            .boolean => |v| if (v) "'True'" else "'False'",
            .string => |s| fmt(a, "\"{s}\"", .{s}),
            .tag => |t| fmt(a, "'{s}'", .{t}),
            .nonempty => |v| if (v) "a non-empty list" else "'[]'",
            else => "",
        };
    }

    const RefinedVar = struct { name: Str, fact: Fact, origin: Loc };

    fn lookupRefined(b: *Body, name: Str) ?RefinedVar {
        var i = b.locals.items.len;
        while (i > 0) {
            i -= 1;
            const v = b.locals.items[i];
            if (!eq(v.name, name)) continue;
            const f: Fact = if (v.fact == .unknown and v.variant != null) Fact.variant(v.variant.?) else v.fact;
            if (f == .unknown or f == .saved_subject) return null;
            const orig = v.origin orelse return null;
            if (orig.line == 0 or orig.path.len == 0) return null;
            return .{ .name = name, .fact = f, .origin = orig };
        }
        return null;
    }

    fn findRefinedVar(b: *Body, e: Expr) ?RefinedVar {
        return switch (e.data) {
            .name => |name| b.lookupRefined(name),
            .neg => |inner| b.findRefinedVar(inner),
            .block => |xs| if (xs.len == 1 and xs[0].binding == null) b.findRefinedVar(xs[0].value) else null,
            .binary => |x| b.findRefinedVar(x.lhs) orelse b.findRefinedVar(x.rhs),
            else => null,
        };
    }

    fn findFailingConjunct(b: *Body, e: Expr) Expr {
        if (e.data == .block and e.data.block.len == 1 and e.data.block[0].binding == null)
            return b.findFailingConjunct(e.data.block[0].value);
        if (e.data == .match) {
            const x = e.data.match;
            if (x.arms.len == 2 and x.arms[0].pattern.loc.line == e.loc.line and x.arms[0].pattern.loc.column == e.loc.column and
                x.arms[1].body.data == .name and eq(x.arms[1].body.data.name, "False"))
            {
                const lf = b.fact(x.value);
                if (lf == .boolean and !lf.boolean) return b.findFailingConjunct(x.value);
                return b.findFailingConjunct(x.arms[0].body);
            }
        }
        return e;
    }

    fn attachRefinedLabel(b: *Body, loc: Loc, e: Expr) Error!void {
        if (b.findRefinedVar(e)) |rv| {
            if (rv.origin.line != loc.line or rv.origin.column != loc.column or !eq(rv.origin.path, loc.path)) {
                const fs = try formatFact(b.c.a, rv.fact);
                if (fs.len > 0) {
                    const msg = try fmt(b.c.a, "'{s}' was narrowed to {s} here", .{ rv.name, fs });
                    try b.c.d.setLabels(&.{.{ .loc = rv.origin, .message = msg }});
                }
            }
        }
    }

    fn failFalseCondition(b: *Body, loc: Loc, e: Expr, code: Str, message: Str) Error {
        const cond = b.findFailingConjunct(e);
        var hint: Str = "";
        if (cond.data == .binary) {
            const x = cond.data.binary;
            const lf = b.fact(x.lhs);
            const rf = b.fact(x.rhs);
            const ls = try formatFact(b.c.a, lf);
            const rs = try formatFact(b.c.a, rf);
            if (x.lhs.data == .name and !constructor(x.lhs.data.name) and ls.len > 0) {
                hint = try fmt(b.c.a, "The prover knows '{s}' is {s} at this point.", .{ x.lhs.data.name, ls });
            } else if (x.rhs.data == .name and !constructor(x.rhs.data.name) and rs.len > 0) {
                hint = try fmt(b.c.a, "The prover knows '{s}' is {s} at this point.", .{ x.rhs.data.name, rs });
            } else if (ls.len > 0 and rs.len > 0) {
                hint = try fmt(b.c.a, "The prover deduced the left-hand side is {s} and the right-hand side is {s}.", .{ ls, rs });
            } else if (ls.len > 0) {
                hint = try fmt(b.c.a, "The prover deduced the left-hand side is {s}, so this comparison is always false.", .{ls});
            } else if (rs.len > 0) {
                hint = try fmt(b.c.a, "The prover deduced the right-hand side is {s}, so this comparison is always false.", .{rs});
            } else {
                hint = "Any 'Int' is within -9223372036854775808..9223372036854775807, so this comparison is always false.";
            }
        } else {
            hint = "The condition evaluates to 'False' at compile time.";
        }
        try b.attachRefinedLabel(loc, cond);
        return b.c.d.failWith(loc, code, hint, "{s}", .{message});
    }

    fn formatPatExpectation(a: std.mem.Allocator, p: m.Pattern) Error!Str {
        return switch (p.data) {
            .int => |n| fmt(a, "'{d}'", .{n}),
            .string => |s| fmt(a, "\"{s}\"", .{s}),
            .name => |n| fmt(a, "'{s}'", .{n}),
            .constructor => |k| blk: {
                if (eq(k.name, "Alias$")) break :blk formatPatExpectation(a, k.args[0]);
                if (eq(k.name, "Prefix$")) break :blk fmt(a, "prefix \"{s}\"", .{k.args[0].data.string});
                if (eq(k.name, "List$Nil")) break :blk "'[]'";
                if (eq(k.name, "List$Cons")) break :blk "a non-empty list";
                if (tagName(k.name)) |tag| break :blk fmt(a, "'{s}'", .{tag});
                break :blk fmt(a, "'{s}'", .{k.name});
            },
            .float => "this pattern",
        };
    }

    fn findImpossibleLeaf(b: *Body, p: m.Pattern, e: Expr) struct { pat: m.Pattern, expr: Expr } {
        if (e.data == .block and e.data.block.len == 1 and e.data.block[0].binding == null)
            return b.findImpossibleLeaf(p, e.data.block[0].value);
        const value = b.fact(e);
        if (value == .saved_subject) return b.findImpossibleLeaf(p, value.saved_subject);
        if (p.data == .constructor) {
            const k = p.data.constructor;
            if (eq(k.name, "Alias$")) return b.findImpossibleLeaf(k.args[0], e);
            if ((eq(k.name, "List$Cons") or tupleArity(k.name) != null) and e.data == .call and eq(e.data.call.name, k.name)) {
                for (k.args, e.data.call.args) |pat, arg| {
                    if (b.impossible(pat, arg)) return b.findImpossibleLeaf(pat, arg);
                }
            }
        }
        return .{ .pat = p, .expr = e };
    }

    fn failImpossiblePattern(b: *Body, loc: Loc, p: m.Pattern, e: Expr) Error {
        const leaf = b.findImpossibleLeaf(p, e);
        const val = b.fact(leaf.expr);
        const vs = try formatFact(b.c.a, val);
        const ps = try formatPatExpectation(b.c.a, leaf.pat);
        var hint: Str = "";
        if (vs.len > 0) {
            if (leaf.expr.data == .name and !constructor(leaf.expr.data.name)) {
                hint = try fmt(b.c.a, "The prover knows '{s}' is {s}, which cannot match {s}.", .{ leaf.expr.data.name, vs, ps });
            } else {
                hint = try fmt(b.c.a, "The prover knows this value is {s}, which cannot match {s}.", .{ vs, ps });
            }
        }
        try b.attachRefinedLabel(loc, leaf.expr);
        return b.c.d.failWith(loc, "false_assertion", hint, "assertion pattern can never match", .{});
    }

    fn impossible(b: *Body, p: m.Pattern, e: Expr) bool {
        if (e.data == .block and e.data.block.len == 1 and e.data.block[0].binding == null)
            return b.impossible(p, e.data.block[0].value);
        const value = b.fact(e);
        // Final and annotated patterns consume a parser temporary immediately,
        // before any names can shadow those in the original list or tuple.
        if (value == .saved_subject) return b.impossible(p, value.saved_subject);
        if (value == .tag) if (patternTag(p)) |tag| return !eq(value.tag, tag);
        switch (p.data) {
            .int => |n| return if (value.bounds()) |r| n < r.lo or n > r.hi else false,
            .string => |s| return value == .string and !eq(value.string, s),
            .name => |n| return value == .boolean and eq(n, if (value.boolean) "False" else "True"),
            .constructor => |k| {
                if (eq(k.name, "Alias$")) return b.impossible(k.args[0], e);
                if (eq(k.name, "Prefix$")) return value == .string and !std.mem.startsWith(u8, value.string, k.args[0].data.string);
                if (eq(k.name, "List$Nil")) return value == .nonempty and value.nonempty;
                if (eq(k.name, "List$Cons")) {
                    if (value == .nonempty and !value.nonempty) return true;
                } else if (tupleArity(k.name) == null) return false;
                if (e.data == .call and eq(e.data.call.name, k.name)) {
                    for (k.args, e.data.call.args) |pat, arg| if (b.impossible(pat, arg)) return true;
                }
            },
            .float => {},
        }
        return false;
    }

    fn access(b: *Body, e: Expr, key: Str, receiver: Expr) Error!Ty {
        const c = b.c;
        const t = (b.expr(receiver) catch |err| blk: {
            try c.recordError(err);
            break :blk try c.poison();
        }).root();
        if (Check.isPoison(t)) return c.poison();
        if (t.variable()) return c.d.fail(e.loc, "cannot infer receiver type for '.{s}'; add a type annotation", .{key});
        if (std.ascii.isDigit(key[0])) {
            const n = tupleArity(t.name) orelse return c.d.fail(e.loc, "expected a tuple, got {s}", .{t.displayName()});
            const i = std.fmt.parseUnsigned(u32, key, 10) catch return c.d.fail(e.loc, "tuple index out of bounds", .{});
            if (i >= n) return c.d.fail(e.loc, "tuple index {d} out of bounds", .{i});
            try b.f.uses.put(c.a, e, .{ .sig = t, .projection = .{ .constructor = t.name, .index = i } });
            return t.args[i];
        }
        const data = c.data.get(t.name) orelse return c.d.fail(e.loc, "unknown field '{s}' on {s}", .{ key, t.displayName() });
        if ((data.mod != b.f.mod and !data.decl.constructorsPublic()) or m.nativeHandle(c.mods[data.mod].path, data.decl.name)) {
            return c.d.failWith(e.loc, "", try c.privateTypeHint(data), "private type '{s}'", .{data.decl.name});
        }
        const tag = b.known(receiver);
        var projection: ?Projection = null;
        var field: ?Ty = null;
        for (data.decl.variants) |v| {
            if (tag != null and !eq(tag.?, v.name)) continue;
            const i = for (v.fields, 0..) |r, i| {
                if (eq(r.label, key)) break i;
            } else {
                var best = diag.BestMatch.init(key);
                for (v.fields) |r| if (r.label.len != 0) best.consider(r.label);
                const hint = if (best.result()) |suggestion| try fmt(c.a, "Did you mean '.{s}'?", .{suggestion}) else "";
                return c.d.failWith(e.loc, "", hint, "unknown field '{s}' on variant '{s}'", .{ key, v.name });
            };
            const ty = c.scopes[data.mod].values.get(v.name).?.sig.args[i];
            if (projection) |prev| {
                if (prev.index != i or !field.?.same(ty)) return c.d.fail(e.loc, "field '{s}' is not common to all variants", .{key});
            } else {
                projection = .{
                    .constructor = try fmt(c.a, "0:{s}.{s}", .{ c.mods[data.mod].name, v.name }),
                    .index = @intCast(i),
                    .check_tag = tag != null and data.decl.variants.len > 1,
                };
                field = ty;
            }
        }
        if (field == null) return c.d.fail(e.loc, "unknown field '{s}'", .{key});
        try b.f.uses.put(c.a, e, .{ .sig = t, .projection = projection });
        var sub: Sub = .empty;
        try data.scheme.bind(c.a, &sub, t);
        return c.substitute(field.?, &sub, false);
    }

    fn update(b: *Body, e: Expr, use: Use) Error!Ty {
        const c = b.c;
        if (Check.isPoison(use.sig)) return c.poison();
        const x = e.data.call;
        const tag = tagName(x.name) orelse return c.d.fail(e.loc, "expected a record constructor", .{});
        const result = use.sig.result();
        const data = c.data.get(result.name) orelse return c.d.fail(e.loc, "expected a record constructor", .{});
        // A fresh input scheme allows changing a type parameter iff none
        // of the fields copied from the old value constrain it.
        var sub: Sub = .empty;
        const input = try c.substitute(c.scopes[data.mod].values.get(tag).?.sig, &sub, false);
        const base_ty = b.expr(x.args[0]) catch |err| blk: {
            try c.recordError(err);
            break :blk try c.poison();
        };
        c.unifyWith(x.args[0].loc, input.result(), base_ty, .{ .record_update = x.name }) catch |err| {
            try c.recordError(err);
        };
        if (!Check.isPoison(base_ty) and data.decl.variants.len > 1 and !eq(b.known(x.args[0]) orelse "", tag))
            return c.d.fail(e.loc, "record update requires a known '{s}' variant", .{x.name});
        for (x.args[1..], 0..) |arg, i| {
            const actual = if (arg.data == .name and eq(arg.data.name, "inherit$")) input.args[i] else (b.expr(arg) catch |err| blk: {
                try c.recordError(err);
                break :blk try c.poison();
            });
            c.unifyWith(arg.loc, use.sig.args[i], actual, .{ .record_update = x.name }) catch |err| {
                try c.recordError(err);
            };
        }
        var resolved = use;
        resolved.update_base = input.result();
        try b.f.uses.put(c.a, e, resolved);
        return result;
    }
    fn find(b: *Body, name: Str) !?Ty {
        var i = b.locals.items.len;
        while (i > 0) {
            i -= 1;
            const v = b.locals.items[i];
            if (!eq(v.name, name)) continue;
            // Every intervening closure must be able to build the next one.
            for (b.lambdas.items) |*l| {
                if (i >= l.base) continue;
                for (l.captures.items) |old| {
                    if (eq(old.name, name)) break;
                } else try l.captures.append(b.c.a, v);
            }
            return v.ty;
        }
        return null;
    }
    fn pattern(b: *Body, p: *const m.Pattern, t: Ty) Error!void {
        const c = b.c;
        const name = switch (p.data) {
            .float => return c.unifyWith(p.loc, t, try c.atom("Float"), .pattern),
            .int, .string => return c.unifyWith(p.loc, t, try c.atom(if (p.data == .int) "Int" else "String"), .pattern),
            .name => |n| if (constructor(n)) n else return b.bind(n, t),
            .constructor => |k| k.name,
        };
        const args: []const m.Pattern = if (p.data == .constructor) p.data.constructor.args else &.{};
        if (eq(name, "Bits$")) {
            try c.unifyWith(p.loc, t, try c.atom("0:flint/bit_array.BitArray"), .pattern);
            for (args) |*segment| {
                const k = segment.data.constructor;
                const size = k.bit_size.?;
                try c.unifyWith(size.loc, try c.atom("Int"), try b.expr(size), .bit_size);
                const read = try c.lookup(b.f, segment.loc, k.name, &.{});
                // read_string consumes a literal; other reads return
                // Result(#(value, rest), Nil). Bind only after the size.
                const field = if (eq(k.name, m.bit_prefix ++ "read_string")) read.sig.args[1] else read.sig.result().args[0].args[0];
                try b.pattern(&k.args[0], field);
            }
            return;
        }
        if (eq(name, "Alias$") or eq(name, "Prefix$")) {
            try b.pattern(&args[0], t);
            if (args.len == 3) try b.bind(args[2].data.name, t);
            const alias = args[1].data.name;
            try b.bind(alias, t);
            if (!eq(alias, "_")) {
                const local = &b.locals.items[b.locals.items.len - 1];
                local.variant = patternTag(args[0]);
                local.origin = args[0].loc;
            }
            return;
        }
        const use = try c.lookup(b.f, p.loc, name, &.{});
        if (use.sig.args.len != args.len + 1) return c.d.fail(p.loc, "pattern '{s}' expects {d} fields", .{ name, use.sig.args.len - 1 });
        try c.unifyWith(p.loc, t, use.sig.result(), .pattern);
        if (use.generic_ctor) try b.f.generic_patterns.put(c.a, p, use.sig.result());
        for (args, 0..) |*arg, i| try b.pattern(arg, use.sig.args[i]);
    }
    fn narrow(b: *Body, e: Expr, p: m.Pattern, base: usize) Error!void {
        if (e.data == .call) {
            const x = e.data.call;
            if (eq(x.name, "echo$")) return b.narrow(x.args[0], p, base);
            if (tupleArity(x.name) != null and p.data == .constructor and eq(p.data.constructor.name, x.name)) {
                for (x.args, p.data.constructor.args) |arg, pat| try b.narrow(arg, pat, base);
            }
            return;
        }
        if (e.data != .name) return;
        const tag = patternTag(p) orelse return;
        const name = e.data.name;
        // A pattern binding shadows the original subject.
        for (b.locals.items[base..]) |v| if (eq(v.name, name)) return;
        const ty = try b.find(name) orelse return;
        try b.locals.append(b.c.a, .{ .name = name, .ty = ty, .variant = tag, .origin = p.loc });
    }

    fn expr(b: *Body, e: Expr) Error!Ty {
        return b.exprAs(e, null, .plain);
    }
    fn exprAs(b: *Body, e: Expr, context: ?Ty, expected_why: Expectation) Error!Ty {
        const c = b.c;
        const loc = e.loc;
        // Like parser.enter, bound active frames. A lookup can enter a new
        // body before this expression returns, even in acyclic programs.
        if (c.inference_depth >= 512) return c.d.fail(loc, "type inference too deep", .{});
        c.inference_depth += 1;
        defer c.inference_depth -= 1;
        const base = b.locals.items.len;
        defer b.locals.shrinkRetainingCapacity(base);
        if (b.f.decl.constant) switch (e.data) {
            .int, .float, .string, .name => {},
            .neg => |x| if (x.data != .int and x.data != .float) return c.d.fail(loc, "expected a constant literal", .{}),
            .call => |x| if (!constructor(x.name) and !eq(x.name, "concat$") and !std.mem.startsWith(u8, x.name, m.bit_prefix)) return c.d.fail(loc, "function calls are not allowed in a constant", .{}),
            else => return c.d.fail(loc, "expected a constant expression", .{}),
        };
        switch (e.data) {
            .unsafe_block => |x| return b.expr(x),
            .int => return c.atom("Int"),
            .float => return c.atom("Float"),
            .string => return c.atom("String"),
            .name => |n| {
                if (try b.find(n)) |t| return t;
                const use = try c.lookup(b.f, loc, n, b.locals.items);
                if (constructor(n) and use.sig.args.len == 1) {
                    if (use.generic_ctor) try b.f.uses.put(c.a, e, use);
                    return use.sig.result();
                }
                try b.f.uses.put(c.a, e, use);
                if (use.target != null and use.target.?.decl.constant) return use.sig.result();
                return use.sig;
            },
            .call => |x| {
                if (std.mem.startsWith(u8, x.name, "access$")) return b.access(e, x.name[7..], x.args[0]);
                if (eq(x.name, "echo$") or eq(x.name, "assert$") or eq(x.name, "panic$")) {
                    // Failure never returns, so its type comes from the surrounding expression.
                    const value = if (eq(x.name, "echo$")) try b.expr(x.args[0]) else try c.atom("");
                    const kind: Str = if (eq(x.name, "echo$")) "echo" else if (eq(x.name, "assert$")) "assert" else "panic";
                    if (x.args.len == 2) try c.unifyWith(x.args[1].loc, try c.atom("String"), try b.expr(x.args[1]), .{ .message = kind });
                    try b.f.uses.put(c.a, e, .{ .sig = value });
                    return value;
                }
                const use: Use = if (try b.find(x.name)) |t| .{ .sig = t, .local = true } else (c.lookup(b.f, loc, x.name, b.locals.items) catch |err| {
                    try c.recordError(err);
                    for (x.args) |arg| _ = b.expr(arg) catch |arg_err| {
                        try c.recordError(arg_err);
                    };
                    return c.poison();
                });
                if (x.labels.len != 0) return b.update(e, use);
                // A constant's nullary accessor returns the callable value.
                const callable = if (use.target != null and use.target.?.decl.constant) use.sig.result() else use.sig;
                if (Check.isPoison(callable)) {
                    for (x.args) |arg| _ = b.expr(arg) catch |arg_err| {
                        try c.recordError(arg_err);
                    };
                    return c.poison();
                }
                if (callable.root().name.len == 0) {
                    const args = try c.a.alloc(Ty, x.args.len + 1);
                    for (args) |*t| t.* = try c.atom("");
                    try c.unify(loc, callable, try c.ty("fn", args));
                }
                const sig = callable.root();
                const display = if (eq(x.name, "0callee")) "pipe target" else x.name;
                if (!eq(sig.name, "fn")) {
                    c.recordError(c.d.fail(loc, "'{s}' is not callable", .{display})) catch |err| return err;
                    for (x.args) |arg| _ = b.expr(arg) catch |arg_err| {
                        try c.recordError(arg_err);
                    };
                    return c.poison();
                }
                // Gleam pipe.rs: only a call already supplied with all its
                // arguments applies its result to the left-hand value.
                if (x.piped and sig.args.len == x.args.len) {
                    const callee = try c.node(loc, .{ .call = .{ .name = x.name, .args = x.args[1..] } });
                    const block = try m.Expr.applyPipe(c.a, x.args[0], callee);
                    const result = try b.expr(block);
                    try b.f.uses.put(c.a, e, .{ .sig = result, .returned_pipe = block });
                    return result;
                }
                if (sig.args.len != x.args.len + 1) {
                    // foreign.zig marks uppercase C names with an unspellable
                    // leading digit so they aren't treated as constructors.
                    const name = if (std.mem.find(u8, x.name, ".0")) |dot| try fmt(c.a, "{s}{s}", .{ x.name[0 .. dot + 1], x.name[dot + 2 ..] }) else display;
                    const arity = sig.args.len - 1;
                    try c.recordError(c.d.fail(loc, "'{s}' expects {d} argument{s}, got {d}", .{ name, arity, if (arity == 1) "" else "s", x.args.len }));
                    for (x.args) |arg| _ = b.expr(arg) catch |arg_err| {
                        try c.recordError(arg_err);
                    };
                    return c.poison();
                }
                for (x.args, 0..) |arg, i| {
                    const expected = sig.args[i];
                    const call_why = expectationForCall(x.name, i + 1);
                    const actual = b.exprAs(arg, expected, call_why) catch |err| blk: {
                        try c.recordError(err);
                        break :blk try c.poison();
                    };
                    const first = expected.fixed_at;
                    c.unifyWith(arg.loc, expected, actual, call_why) catch |err| {
                        if (use.local and err == error.InvalidProgram and first != null) {
                            const suffix = try fmt(c.a, "; local '{s}' is monomorphic (constrained at {s}:{d}:{d}); use the module function directly for different types", .{ x.name, first.?.path, first.?.line, first.?.column });
                            c.d.message = try fmt(c.a, "{s}{s}", .{ c.d.message, suffix });
                            c.d.reason = try fmt(c.a, "{s}{s}", .{ c.d.reason, suffix });
                            c.d.original = first;
                        }
                        try c.recordError(err);
                    };
                }
                try b.f.uses.put(c.a, e, use);
                return sig.result();
            },
            .lambda => |l| {
                const sig = try c.signature(b.f, l.params, l.result);
                // Earlier arguments can establish a callback's receiver
                // type before its body selects a record or tuple field.
                if (context) |t| if (eq(t.root().name, "fn")) c.unifyWith(loc, t, sig, expected_why) catch |err| {
                    try c.recordError(err);
                };
                try b.lambdas.append(c.a, .{ .base = base });
                errdefer _ = b.lambdas.pop();
                try b.params(l.params, sig);
                const body_ty = b.expr(l.body) catch |err| blk: {
                    try c.recordError(err);
                    break :blk try c.poison();
                };
                c.unifyWith(l.body.loc, sig.result(), body_ty, .{ .return_type = "" }) catch |err| {
                    try c.recordError(err);
                };
                try b.f.uses.put(c.a, e, .{ .sig = sig, .captures = b.lambdas.pop().?.captures.items });
                return sig;
            },
            .neg => |x| {
                if (x.data == .float) return c.atom("Float");
                const t = try c.atom("Int");
                const inner = b.expr(x) catch |err| blk: {
                    try c.recordError(err);
                    break :blk try c.poison();
                };
                c.unifyWith(x.loc, t, inner, .unary_neg) catch |err| {
                    try c.recordError(err);
                };
                return t;
            },
            .binary => |x| {
                const left = b.expr(x.lhs) catch |err| blk: {
                    try c.recordError(err);
                    break :blk try c.poison();
                };
                const right = b.expr(x.rhs) catch |err| blk: {
                    try c.recordError(err);
                    break :blk try c.poison();
                };
                const op_sym = x.op.symbol();
                if (x.op == .eq or x.op == .ne) {
                    c.unifyWith(loc, left, right, .{ .binary_op = op_sym }) catch |err| {
                        try c.recordError(err);
                    };
                    // Choose a schema only after the caller fixes type variables.
                    try b.f.uses.put(c.a, e, .{ .sig = left });
                    return c.atom("Bool");
                }
                const number = try c.atom(if (x.op.floatSymbol() != null) "Float" else "Int");
                c.unifyWith(x.lhs.loc, number, left, .{ .binary_op = op_sym }) catch |err| {
                    try c.recordError(err);
                };
                c.unifyWith(x.rhs.loc, number, right, .{ .binary_op = op_sym }) catch |err| {
                    try c.recordError(err);
                };
                return switch (x.op) {
                    .lt, .gt, .le, .ge, .flt, .fgt, .fle, .fge => c.atom("Bool"),
                    else => number,
                };
            },
            .block => |stmts| {
                var last: ?Ty = null;
                for (stmts, 0..) |s, i| {
                    const val = b.expr(s.value) catch |err| blk: {
                        try c.recordError(err);
                        break :blk try c.poison();
                    };
                    if (c.lint != null and s.binding == null and i + 1 < stmts.len)
                        try c.lint_discards.append(c.a, .{ .f = b.f, .loc = s.loc, .value = s.value, .ty = val });
                    var bound_ty = val;
                    if (s.binding == null and s.value.data == .match) {
                        const x = s.value.data.match;
                        if (x.arms.len == 2 and x.arms[1].body.data == .call and eq(x.arms[1].body.data.call.name, "assert$") and
                            eq(x.arms[1].pattern.data.name, "False") and !try b.assume(x.value))
                        {
                            try c.recordError(b.failFalseCondition(s.loc, x.value, "false_assertion", "assertion is always false"));
                        }
                    }
                    if (s.ty) |r| {
                        const ann = c.annotation(b.f.mod, b.f, &.{}, r) catch |err| blk: {
                            try c.recordError(err);
                            break :blk try c.poison();
                        };
                        var ann_ok = true;
                        c.unifyWith(s.value.loc, ann, val, .{ .let_annotation = s.binding orelse "" }) catch |err| {
                            try c.recordError(err);
                            ann_ok = false;
                        };
                        bound_ty = if (ann_ok) ann else try c.poison();
                    }
                    last = bound_ty;
                    if (s.binding) |n| {
                        const value: Fact = if (eq(n, "subject$")) .{ .saved_subject = s.value } else if (eq(n, "_")) .unknown else b.fact(s.value);
                        if (eq(n, "guard$")) {
                            if (!validGuard(s.value, false)) {
                                try c.recordError(c.d.fail(s.loc, "invalid case guard", .{}));
                            } else {
                                c.unifyWith(s.loc, try c.atom("Bool"), bound_ty, .case_guard) catch |err| {
                                    try c.recordError(err);
                                };
                                if (!try b.assume(s.value)) {
                                    try c.recordError(b.failFalseCondition(s.loc, s.value, "invalid_guard", "case guard is always false"));
                                }
                            }
                        }
                        const variant = b.known(s.value);
                        try b.bind(n, bound_ty);
                        if (!eq(n, "_")) {
                            const local = &b.locals.items[b.locals.items.len - 1];
                            local.variant = variant;
                            local.fact = value;
                            local.origin = s.loc;
                        }
                    }
                }
                return last orelse c.atom("Nil");
            },
            .match => |x| {
                const t = b.expr(x.value) catch |err| blk: {
                    try c.recordError(err);
                    break :blk try c.poison();
                };
                if (c.lint != null) try c.lint_matches.append(c.a, .{ .f = b.f, .match = e, .ty = t });
                const result = try c.atom("");
                var previous: []Binding = &.{};
                var first: usize = 0;
                var group_ok = true;
                var branch_mismatch = false;
                for (x.arms, 0..) |*arm, i| {
                    var pat_ok = true;
                    b.pattern(&arm.pattern, t) catch |err| {
                        try c.recordError(err);
                        pat_ok = false;
                        group_ok = false;
                    };
                    // Alternatives share one expression and its specialization demands.
                    const bindings = b.locals.items[base..];
                    if (i > first and pat_ok and group_ok) {
                        const at = arm.pattern.loc;
                        if (previous.len != bindings.len) {
                            try c.recordError(c.d.fail(at, "inconsistent alternative bindings", .{}));
                            group_ok = false;
                        } else {
                            for (previous) |*old| {
                                for (bindings) |*new| {
                                    if (!eq(old.name, new.name)) continue;
                                    c.unifyWith(at, old.ty, new.ty, .{ .alternative_binding = old.name }) catch |err| {
                                        try c.recordError(err);
                                    };
                                    if (!eq(old.variant orelse "", new.variant orelse "")) old.variant = null;
                                    new.variant = old.variant;
                                    break;
                                } else {
                                    try c.recordError(c.d.fail(at, "inconsistent alternative bindings", .{}));
                                    group_ok = false;
                                }
                            }
                        }
                    }
                    if (i + 1 < x.arms.len and x.arms[i + 1].body == arm.body) {
                        if (first == i) previous = try c.a.dupe(Binding, bindings);
                    } else {
                        if (pat_ok) {
                            if (first == i) {
                                try b.narrow(x.value, arm.pattern, base);
                            } else if (patternTag(arm.pattern)) |tag| {
                                for (x.arms[first..i]) |alt| {
                                    if (!eq(tag, patternTag(alt.pattern) orelse "")) break;
                                } else if (tupleArity(tag) == null) try b.narrow(x.value, arm.pattern, base);
                            }
                        }
                        const body_ty = b.expr(arm.body) catch |err| blk: {
                            try c.recordError(err);
                            break :blk try c.poison();
                        };
                        c.unifyWith(arm.body.loc, result, body_ty, .case_branch) catch |err| {
                            try c.recordError(err);
                            branch_mismatch = true;
                        };
                        first = i + 1;
                        group_ok = true;
                    }
                    b.locals.shrinkRetainingCapacity(base);
                }
                // The parser reserves assert$ for the fallback arm. Check
                // after both arms, including the lazy message, have typed.
                if (!Check.isPoison(t) and x.arms.len == 2 and x.arms[1].body.data == .call and eq(x.arms[1].body.data.call.name, "assert$") and
                    b.impossible(x.arms[0].pattern, x.value))
                {
                    if (eq(x.arms[1].pattern.data.name, "False")) return b.failFalseCondition(loc, x.value, "false_assertion", "assertion is always false");
                    return b.failImpossiblePattern(loc, x.arms[0].pattern, x.value);
                }
                return if (branch_mismatch) c.poison() else result;
            },
        }
    }
};

// Reynolds, Definitional Interpreters for Higher-Order Programming Languages
// (1972): one sum and one apply per concrete arrow. A variant's fields are
// exactly the free locals of its lambda. Ordinary box ownership therefore
// retains and releases even nested environments without a second runtime.
const Family = struct {
    loc: Loc,
    sig: Ty,
    name: Str,
    apply: Str,
    variants: List(m.Variant) = .empty,
    arms: List(m.Arm) = .empty,

    fn emit(f: *Family, c: *Check, functions: *List(m.FnDecl)) !void {
        const loc = f.loc;
        const params = try c.a.alloc(m.Param, f.sig.args.len);
        params[0] = .{ .loc = loc, .name = "env", .ty = try c.ref(loc, f.sig) };
        for (params[1..], 0..) |*p, i| p.* = .{ .loc = loc, .name = try fmt(c.a, "0arg{d}", .{i}), .ty = try c.ref(loc, f.sig.args[i]) };
        const env = try c.node(loc, .{ .name = "env" });
        // An unused higher-order definition can have no possible callers.
        // Model the empty sum by an unconstructible recursive variant.
        const body = if (f.variants.items.len == 0) blk: {
            try f.variants.append(c.a, .{ .loc = loc, .name = try fmt(c.a, "Empty{s}", .{f.name}), .fields = try c.a.dupe(m.TypeRef, &.{params[0].ty.?}) });
            const args = try c.a.alloc(Expr, params.len);
            for (args, params) |*arg, p| arg.* = try c.node(loc, .{ .name = p.name });
            break :blk try c.node(loc, .{ .call = .{ .name = f.apply, .args = args } });
        } else try c.node(loc, .{ .match = .{ .value = env, .arms = f.arms.items } });
        try c.types.append(c.a, .{ .loc = loc, .public = false, .name = f.name, .variants = f.variants.items });
        try functions.append(c.a, .{ .loc = loc, .public = false, .name = f.apply, .params = params, .result = try c.ref(loc, f.sig.result()), .body = body });
    }
};
const Instance = struct {
    f: *Function,
    sig: Ty,
    name: Str,
    caller: Loc,
    sub: Sub = .empty,
    next_closure: usize = 0,

    fn emit(inst: *Instance, c: *Check) !void {
        try inst.f.sig.bind(c.a, &inst.sub, inst.sig);
        var out = inst.f.decl;
        out.name = inst.name;
        const params = try c.a.dupe(m.Param, out.params);
        for (params, 0..) |*p, i| p.ty = try c.ref(p.loc, inst.sig.args[i]);
        out.params = params;
        out.result = try c.ref(out.loc, inst.sig.result());
        const inspect = eq(c.mods[inst.f.mod].path, "<flint/inspect>") and eq(inst.f.decl.name, "text");
        if (inspect or (eq(c.mods[inst.f.mod].path, "<flint/dict>") and eq(inst.f.decl.name, "hash"))) {
            const item = try c.node(out.loc, .{ .name = params[0].name });
            const layout = try c.node(out.loc, .{ .string = try schema(c, inst.sig.args[0], if (inspect) null else inst.caller) });
            if (inspect) {
                const show = c.scopes[inst.f.mod].values.get("show").?;
                _ = try c.instance(show.target.?, show.sig, out.loc);
                const word = try c.node(out.loc, .{ .call = .{ .name = "word$", .args = try c.a.dupe(Expr, &.{item}) } });
                out.body = try c.node(out.loc, .{ .call = .{ .name = "show", .args = try c.a.dupe(Expr, &.{ word, layout }) } });
            } else if (layout.data.string.len == 1) {
                out.body = try c.node(out.loc, .{ .call = .{ .name = "hash$", .args = try c.a.dupe(Expr, &.{ item, layout }) } });
            } else {
                const word = try c.node(out.loc, .{ .call = .{ .name = "word$", .args = try c.a.dupe(Expr, &.{item}) } });
                out.body = try c.node(out.loc, .{ .call = .{ .name = try c.structure(inst.f, out.loc, "0:flint/structure.hash"), .args = try c.a.dupe(Expr, &.{ word, layout }) } });
            }
        } else out.body = try inst.expr(c, out.body);
        try c.scopes[inst.f.mod].output.append(c.a, out);
    }
    // Keep the user's call site through Set -> Dict -> trie helpers. Only
    // specialization knows whether the concrete key supports equality.
    fn sourceLoc(inst: *Instance, loc: Loc) Loc {
        return if (trusted(loc.path)) inst.caller else loc;
    }
    fn callee(inst: *Instance, c: *Check, loc: Loc, name: Str, use: Use, sig: Ty) !Str {
        if (use.generic_ctor) return c.ctorRef(loc, name, sig.result());
        if (use.prints_int) {
            const print = "0:flint/inspect.println_int";
            return inst.callee(c, loc, print, try c.lookup(inst.f, loc, print, &.{}), sig);
        }
        const target = use.target orelse return name;
        const path = c.mods[target.mod].path;
        const actor = eq(path, "<flint/actor>");
        const launch = actor and (eq(target.decl.name, "actor_launch") or eq(target.decl.name, "actor_serve"));
        if (eq(path, "<flint/task>") or launch) {
            const task = target.decl.name;
            // race, race_ok, with_timeout and blocking take their callback first.
            const first = eq(task, "race") or eq(task, "race_ok") or eq(task, "with_timeout") or eq(task, "blocking");
            if (actor or first or eq(task, "start") or std.mem.find(u8, task, "map") != null) {
                var seen: std.StringHashMapUnmanaged(void) = .empty;
                defer seen.deinit(c.a);
                const at = if (actor) inst.caller else loc;
                for (sig.args[if (first) 0 else 1].args) |payload| try c.transferable(at, payload, &seen);
            }
        }
        // DESIGN §18: a channel, reply, select or mailbox payload crosses threads.
        const channel = eq(path, "<flint/channel>") or eq(path, "<flint/select>");
        const channel_value = channel and std.mem.startsWith(u8, target.decl.name, "chan_") and std.mem.endsWith(u8, target.decl.name, "_value");
        // DESIGN §18: an owner thread receives init and exchanges q, p and e.
        // Only native_launch introduces them; the other primitives reuse them.
        if (actor and eq(target.decl.name, "native_launch")) {
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(c.a);
            try c.transferable(inst.caller, sig.args[2], &seen);
            try c.transferable(inst.caller, sig.result(), &seen);
        }
        const mailbox = std.mem.startsWith(u8, target.decl.name, "actor_") and !eq(target.decl.name, "actor_take") and
            !eq(target.decl.name, "actor_name");
        if (channel_value or (m.actorPrimitive(path, target.decl.name) and !launch and mailbox)) {
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(c.a);
            // Report the user's call of the public wrapper, not its body.
            const at = if (actor or eq(loc.path, "<flint/channel>") or eq(loc.path, "<flint/select>")) inst.caller else loc;
            try c.transferable(at, sig.args[sig.args.len - 2], &seen);
        }
        const n = try c.instance(target, sig, inst.sourceLoc(loc));
        if (std.mem.findScalar(u8, name, '.')) |dot| return fmt(c.a, "{s}{s}", .{ name[0 .. dot + 1], n });
        return n;
    }
    // Both dispatchers and specialized loops call lifted functions. Only
    // the former need to allocate an environment and unpack it again.
    fn lift(inst: *Instance, c: *Check, e: Expr, use: Use, sig: Ty, args: []const Expr) Error!m.FnDecl {
        const loc = e.loc;
        // DESIGN §13: number sites only within this concrete owner. Lifted
        // functions stay in its module, but environment tags share a scope.
        const lifted = try fmt(c.a, "0lambda{d}_{s}", .{ inst.next_closure, inst.name });
        inst.next_closure += 1;
        const n = use.captures.len;
        const params = try c.a.alloc(m.Param, n + sig.args.len - 1);
        for (use.captures, 0..) |v, i| {
            params[i] = .{ .loc = loc, .name = v.name, .ty = try c.ref(loc, try c.substitute(v.ty, &inst.sub, true)) };
        }
        for (params[n..], 0..) |*p, i| {
            p.* = if (e.data == .lambda) e.data.lambda.params[i] else .{ .loc = loc, .name = args[i].data.name, .ty = null };
            p.ty = try c.ref(loc, sig.args[i]);
        }
        // Keep the lifted body in its lexical module. In particular the
        // original constructor reference still goes through sema's privacy
        // checks. Only the dispatcher receives a privileged generated name.
        const body = if (e.data == .lambda) try inst.expr(c, e.data.lambda.body) else try c.node(loc, .{ .call = .{ .name = try inst.callee(c, loc, e.data.name, use, sig), .args = args } });
        const fun = m.FnDecl{ .loc = loc, .public = false, .name = lifted, .params = params, .result = try c.ref(loc, sig.result()), .body = body };
        try c.scopes[inst.f.mod].output.append(c.a, fun);
        return fun;
    }
    fn closure(inst: *Instance, c: *Check, e: Expr, use: Use) Error!Expr {
        const loc = e.loc;
        const sig = try c.substitute(use.sig, &inst.sub, true);
        const fam = try c.family(loc, sig);
        const n = use.captures.len;
        const fields = try c.a.alloc(m.TypeRef, n);
        const values = try c.a.alloc(Expr, n);
        const patterns = try c.a.alloc(m.Pattern, n);
        const args = try c.a.alloc(Expr, n + sig.args.len - 1);
        for (use.captures, 0..) |v, i| {
            values[i] = try c.node(loc, .{ .name = v.name });
            const field = try fmt(c.a, "field{d}", .{i});
            patterns[i] = .{ .loc = loc, .data = .{ .name = field } };
            args[i] = try c.node(loc, .{ .name = field });
        }
        for (args[n..], 0..) |*arg, i| arg.* = try c.node(loc, .{ .name = try fmt(c.a, "0arg{d}", .{i}) });
        const lifted = try inst.lift(c, e, use, sig, args);
        for (fields, 0..) |*field, i| field.* = lifted.params[i].ty.?;
        const tag = try fmt(c.a, "Env{x}_{s}", .{ c.mods[inst.f.mod].name, lifted.name });
        const target = try fmt(c.a, "0:{s}.{s}", .{ c.mods[inst.f.mod].name, lifted.name });
        try fam.variants.append(c.a, .{ .loc = loc, .name = tag, .fields = fields });
        try fam.arms.append(c.a, .{ .pattern = .{ .loc = loc, .data = .{ .constructor = .{ .name = tag, .args = patterns } } }, .body = try c.node(loc, .{ .call = .{ .name = target, .args = args } }) });
        if (c.events) |events| try events.append(c.a, .{ .closure = .{ .sig = sig, .variant = fam.variants.getLast(), .arm = fam.arms.getLast() } });
        return c.node(loc, .{ .call = .{ .name = try fmt(c.a, "0:0closures.{s}", .{tag}), .args = values } });
    }

    fn scalar(t: Ty) bool {
        return eq(t.name, "Int") or eq(t.name, "Bool");
    }

    // See Wang & Nadathur, https://arxiv.org/abs/1509.03705 §§3.1, 4.
    // Use the same free variables as closure conversion. A known target
    // avoids dispatch, but says nothing about its effects.
    // Pass scalar captures through the loop. Keep managed environments on
    // the normal path rather than retaining every field at every iteration.
    fn direct(inst: *Instance, c: *Check, e: Expr) Error!bool {
        const use = inst.f.uses.get(e) orelse return false;
        if (e.data == .name) {
            const f = use.target orelse return false;
            return !f.decl.constant and !std.mem.startsWith(u8, c.mods[f.mod].name, "flint/");
        }
        if (e.data != .lambda) return false;
        for (use.captures) |v| if (!scalar(try c.substitute(v.ty, &inst.sub, true))) return false;
        return true;
    }

    // Chen & Parreaux, https://arxiv.org/abs/2410.02232 §2.3, Thm 4.8:
    // pure call-by-value fusion still has termination obligations. Flint
    // also observes effects and the first trap. Only move terminating
    // scalar expressions: even a pure checked add can trap before a
    // previous item's reducer runs in the original eager program.
    fn total(inst: *Instance, e: Expr) bool {
        return switch (e.data) {
            .int => true,
            .name => |n| eq(n, "True") or eq(n, "False") or !inst.f.uses.contains(e),
            .block => |xs| xs.len == 1 and xs[0].binding == null and inst.total(xs[0].value),
            .binary => |x| switch (x.op) {
                .lt, .gt, .le, .ge, .eq, .ne => inst.total(x.lhs) and inst.total(x.rhs),
                .div, .rem => x.rhs.data == .int and x.rhs.data.int > 0 and inst.total(x.lhs),
                else => false,
            },
            else => false,
        };
    }

    fn stage(inst: *Instance, c: *Check, e: Expr, name: Str) Error!?Ty {
        if (e.data != .call or e.data.call.args.len != 2) return null;
        const use = inst.f.uses.get(e) orelse return null;
        const f = use.target orelse return null;
        if (!eq(f.decl.name, name) or !eq(c.mods[f.mod].path, "<flint/list>")) return null;
        const callback = e.data.call.args[1];
        if (callback.data != .lambda or !try inst.direct(c, callback) or !inst.total(callback.data.lambda.body)) return null;
        const sig = try c.substitute(use.sig, &inst.sub, true);
        if (!scalar(sig.args[1].args[0]) or !scalar(sig.args[1].result())) return null;
        return sig.args[0];
    }

    // Static callback, dynamic elements: https://arxiv.org/abs/1612.06668
    // §§4.2, 6.1. Start with the original seed. After each input prefix,
    // the worker has reduced exactly its kept values in order: a rejected
    // head keeps the accumulator, an accepted one calls the step once.
    const Fold = struct {
        params: List(m.Param) = .empty,
        initial: List(Expr) = .empty,
        recur: List(Expr) = .empty,
    };

    fn invoke(inst: *Instance, c: *Check, worker: ?*Fold, callback: Expr, inputs: []const Expr) Error!Expr {
        const use = inst.f.uses.get(callback).?;
        const loc = callback.loc;
        const sig = try c.substitute(use.sig, &inst.sub, true);
        if (callback.data == .name) {
            const name = try inst.callee(c, loc, callback.data.name, use, sig);
            return c.node(loc, .{ .call = .{ .name = name, .args = try c.a.dupe(Expr, inputs) } });
        }
        const lifted = try inst.lift(c, callback, use, sig, &.{});
        const args = try c.a.alloc(Expr, use.captures.len + inputs.len);
        for (use.captures, 0..) |v, i| {
            // A variant branch is still in the caller's lexical scope.
            // Only a recursive worker needs to forward its environment.
            const loop = worker orelse {
                args[i] = try c.node(loc, .{ .name = v.name });
                continue;
            };
            const name = try fmt(c.a, "0env{d}", .{loop.params.items.len});
            try loop.params.append(c.a, .{ .loc = loc, .name = name, .ty = lifted.params[i].ty });
            try loop.initial.append(c.a, try c.node(loc, .{ .name = v.name }));
            args[i] = try c.node(loc, .{ .name = name });
            try loop.recur.append(c.a, args[i]);
        }
        @memcpy(args[use.captures.len..], inputs);
        return c.node(loc, .{ .call = .{ .name = lifted.name, .args = args } });
    }

    fn fold(inst: *Instance, c: *Check, e: Expr, sig: Ty) Error!?Expr {
        const args = e.data.call.args;
        for (args[2..]) |callback| if (!try inst.direct(c, callback)) return null;
        var items = args[0];
        var list = sig.args[0];
        var mapper: ?Expr = null;
        var predicate: ?Expr = null;
        if (args.len == 4) {
            // map_reduce already specifies interleaving, even for effects.
            mapper = args[2];
        } else if (scalar(sig.args[1]) and (args[1].data == .int or args[1].data == .name) and inst.total(args[1])) {
            // Peel only a proven suffix. Any other stages still finish
            // eagerly before the initial value and the first reducer call.
            if (try inst.stage(c, items, "filter")) |t| {
                list = t;
                predicate = items.data.call.args[1];
                items = items.data.call.args[0];
            }
            if (try inst.stage(c, items, "map")) |t| {
                list = t;
                mapper = items.data.call.args[1];
                items = items.data.call.args[0];
            }
        }
        const loc = e.loc;
        const name = try fmt(c.a, "0fold{d}_{s}", .{ inst.next_closure, inst.name });
        inst.next_closure += 1;
        const result = try c.ref(loc, sig.result());
        var loop: Fold = .{};
        try loop.params.appendSlice(c.a, &.{
            .{ .loc = loc, .name = "0items", .ty = try c.ref(loc, list) },
            .{ .loc = loc, .name = "0acc", .ty = result },
        });
        try loop.initial.appendSlice(c.a, &.{ try inst.expr(c, items), try inst.expr(c, args[1]) });
        const acc = try c.node(loc, .{ .name = "0acc" });
        const head = try c.node(loc, .{ .name = "0head" });
        try loop.recur.appendSlice(c.a, &.{ try c.node(loc, .{ .name = "0tail" }), acc });
        const value = if (mapper) |f| try inst.invoke(c, &loop, f, &.{head}) else head;
        const item = try c.node(loc, .{ .name = "0item" });
        const step = try inst.invoke(c, &loop, args[args.len - 1], &.{ acc, item });
        const next = if (predicate) |f| blk: {
            const keep = try inst.invoke(c, &loop, f, &.{item});
            break :blk try c.node(loc, .{ .match = .{ .value = keep, .arms = try c.a.dupe(m.Arm, &.{
                .{ .pattern = .{ .loc = loc, .data = .{ .name = "True" } }, .body = step },
                .{ .pattern = .{ .loc = loc, .data = .{ .name = "False" } }, .body = acc },
            }) } });
        } else step;
        loop.recur.items[1] = next;
        const more = try c.node(loc, .{ .block = try c.a.dupe(m.Statement, &.{
            .{ .loc = loc, .binding = "0item", .value = value },
            .{ .loc = loc, .binding = null, .value = try c.node(loc, .{ .call = .{ .name = name, .args = loop.recur.items } }) },
        }) });
        const cons = m.Pattern{ .loc = loc, .data = .{ .constructor = .{
            .name = try c.ctorRef(loc, "List$Cons", list),
            .args = try c.a.dupe(m.Pattern, &.{ .{ .loc = loc, .data = .{ .name = "0head" } }, .{ .loc = loc, .data = .{ .name = "0tail" } } }),
        } } };
        const body = try c.node(loc, .{ .match = .{ .value = try c.node(loc, .{ .name = "0items" }), .arms = try c.a.dupe(m.Arm, &.{
            .{ .pattern = cons, .body = more },
            .{ .pattern = .{ .loc = loc, .data = .{ .name = "_" } }, .body = acc },
        }) } });
        try c.scopes[inst.f.mod].output.append(c.a, .{ .loc = loc, .name = name, .public = false, .params = loop.params.items, .result = result, .body = body });
        if (args.len == 3 and items == args[0] and scalar(list.args[0])) {
            if (try inst.countdownFold(c, items, list.args[0], name, loop, step)) |fast| return fast;
        }
        return try c.node(loc, .{ .call = .{ .name = name, .args = loop.initial.items } });
    }

    fn countdownFold(inst: *Instance, c: *Check, items: Expr, element: Ty, name: Str, loop: Fold, step: Expr) Error!?Expr {
        const fusion = @import("list_fusion.zig");
        if (items.data != .call or items.data.call.args.len != 2) return null;
        const use = inst.f.uses.get(items) orelse return null;
        const f = use.target orelse return null;
        // Keep all references in their lexical module. The fallback already
        // requested the original instance and checked its complete body.
        if (f.mod != inst.f.mod or f.decl.constant or use.returned_pipe != null or f.decl.params.len != 2) return null;
        const shape = fusion.recognize(f.decl, items, element.name) orelse return null;
        const recur = f.uses.get(shape.recur) orelse return null;
        if (recur.target != f or recur.returned_pipe != null) return null;
        const sig = try c.substitute(use.sig, &inst.sub, true);
        const gen = try fmt(c.a, "0gen_{s}", .{name});
        var producer = Instance{ .f = f, .sig = sig, .name = gen, .caller = items.loc };
        try f.sig.bind(c.a, &producer.sub, sig);
        const scope = &c.scopes[f.mod];
        return try fusion.emit(c.a, &scope.output, &scope.types, shape, try producer.expr(c, shape.head), gen, name, loop.params.items, loop.initial.items, step);
    }

    // Keep the constraints on both Result fields even when fusion removes
    // the library signature that supplied the type of the unused field.
    fn typed(c: *Check, loc: Loc, t: Ty, value: Expr) Error!Expr {
        return c.node(loc, .{ .block = try c.a.dupe(m.Statement, &.{.{
            .loc = loc,
            .binding = null,
            .ty = try c.ref(loc, t),
            .value = value,
        }}) });
    }

    // Chen & Parreaux, https://arxiv.org/abs/2410.02232 §§2.1, 2.3:
    // cancel a constructor with its immediate consumer. Maps preserve the
    // tag, so one case suffices. Build each arm inside-out, without moving
    // any callback body across another or assuming arbitrary `use` is linear.
    fn chain(inst: *Instance, c: *Check, e: Expr, sig: Ty, target: *Function, option: bool) Error!?Expr {
        const op = target.decl.name;
        const unwrap = eq(op, "unwrap");
        const lazy = eq(op, "lazy_unwrap");
        const recover = eq(op, "try_recover");
        const bind = recover or eq(op, "try") or eq(op, "then");
        const maps = eq(op, "map") or eq(op, "map_error");
        if (!maps and !unwrap and !lazy and !bind) return null;
        const last = e.data.call.args[1];
        if (unwrap) {
            // The eager fallback normally runs on both paths. Never move a
            // computation into just the missing arm, even if it looks pure.
            switch (last.data) {
                .int, .float, .string => {},
                .name => if (inst.f.uses.contains(last)) return null,
                else => return null,
            }
        } else if (last.data != .lambda and !try inst.direct(c, last)) return null;

        var input = if (maps) e else e.data.call.args[0];
        var stages: List(Expr) = .empty;
        while (input.data == .call) {
            const use = inst.f.uses.get(input) orelse break;
            const f = use.target orelse break;
            if (f.mod != target.mod or (!eq(f.decl.name, "map") and !eq(f.decl.name, "map_error"))) break;
            const cb = input.data.call.args[1];
            if (cb.data != .lambda and !try inst.direct(c, cb)) break;
            try stages.append(c.a, input);
            input = input.data.call.args[0];
        }
        // A visible lambda is worth a match on its own: the library calls it
        // at most once, so its captures can stay in scope instead of in a
        // closure. Anything else needs a map whose constructor disappears.
        if (stages.items.len == @intFromBool(maps) and (unwrap or last.data != .lambda)) return null;
        const loc = e.loc;
        const source = if (stages.getLastOrNull()) |first| (try c.substitute(inst.f.uses.get(first).?.sig, &inst.sub, true)).args[0] else sig.args[0];
        const payload = try c.node(loc, .{ .name = "0payload" });
        var values = [2]Expr{ payload, payload };
        while (stages.pop()) |stage_expr| {
            const f = inst.f.uses.get(stage_expr).?.target.?;
            const side = @intFromBool(eq(f.decl.name, "map_error"));
            values[side] = try inst.invoke(c, null, stage_expr.data.call.args[1], &.{values[side]});
        }
        const arms = try c.a.alloc(m.Arm, 2);
        var known: ?Expr = null;
        for (arms, values, 0..) |*arm, value, i| {
            const empty = option and i == 1;
            const tag: Str = if (option) (if (empty) "None" else "Some") else (if (i == 0) "Ok" else "Error");
            const ctor = if (option) try fmt(c.a, "0:flint/option.{s}", .{tag}) else tag;
            const name = if (option) try c.ctorRef(loc, ctor, source) else ctor;
            const field = m.Pattern{ .loc = loc, .data = .{ .name = payload.data.name } };
            arm.pattern = if (empty) .{ .loc = loc, .data = .{ .name = name } } else .{ .loc = loc, .data = .{ .constructor = .{
                .name = name,
                .args = try c.a.dupe(m.Pattern, &.{field}),
            } } };
            if (unwrap or lazy) {
                arm.body = value;
                if (i == 1) {
                    const fallback = if (lazy) try inst.invoke(c, null, last, &.{}) else try inst.expr(c, last);
                    // map_error still runs when unwrap discards its result.
                    arm.body = if (value == payload) fallback else try c.node(loc, .{ .block = try c.a.dupe(m.Statement, &.{
                        .{ .loc = loc, .binding = null, .value = value },
                        .{ .loc = loc, .binding = null, .value = fallback },
                    }) });
                }
            } else if (bind and i == @intFromBool(recover)) {
                arm.body = try inst.invoke(c, null, last, &.{value});
            } else {
                const out = if (option) try c.ctorRef(loc, ctor, sig.result()) else ctor;
                arm.body = if (empty) try c.node(loc, .{ .name = out }) else try c.node(loc, .{ .call = .{ .name = out, .args = try c.a.dupe(Expr, &.{value}) } });
            }
            // A literal constructor's field must still run once, even if
            // this branch ignores it. Keep both callbacks checked above.
            if (empty and input.data == .name and eq(tagName(input.data.name) orelse "", tag)) known = arm.body;
            if (!empty and input.data == .call and input.data.call.args.len == 1 and eq(tagName(input.data.call.name) orelse "", tag)) {
                known = try c.node(loc, .{ .block = try c.a.dupe(m.Statement, &.{
                    .{ .loc = loc, .binding = payload.data.name, .ty = try c.ref(loc, source.args[i]), .value = try inst.expr(c, input.data.call.args[0]) },
                    .{ .loc = loc, .binding = null, .value = arm.body },
                }) });
            }
        }
        const result = known orelse try c.node(loc, .{ .match = .{
            .value = try typed(c, loc, source, try inst.expr(c, input)),
            .arms = arms,
        } });
        return try typed(c, loc, sig.result(), result);
    }
    // Maranget (2007), as in sema.covers: preserve each nested column
    // of the pattern matrix. Only replace generic constructor identities.
    fn pattern(inst: *Instance, c: *Check, p: *const m.Pattern) Error!m.Pattern {
        if (inst.f.generic_patterns.count() == 0 and !c.mods[inst.f.mod].needs_bits) return p.*;
        const ty = inst.f.generic_patterns.get(p);
        if (p.data == .name and ty != null) return .{ .loc = p.loc, .data = .{ .name = try c.ctorRef(p.loc, p.data.name, try c.substitute(ty.?, &inst.sub, true)) } };
        if (p.data != .constructor) return p.*;
        const k = p.data.constructor;
        // sema.bitPattern names these readers itself, so request them here.
        if (k.bit_size != null) {
            for ([_]Str{ k.name, m.bit_prefix ++ "int_at", m.bit_prefix ++ "tail_at", m.bit_prefix ++ "bit_size" }) |reader| {
                const use = try c.lookup(inst.f, p.loc, reader, &.{});
                _ = try c.instance(use.target.?, use.sig, p.loc);
            }
        }
        const name = if (ty) |t| try c.ctorRef(p.loc, k.name, try c.substitute(t, &inst.sub, true)) else k.name;
        const args = try c.a.alloc(m.Pattern, k.args.len);
        for (k.args, args) |*arg, *out| out.* = try inst.pattern(c, arg);
        const size = if (k.bit_size) |n| try inst.expr(c, n) else null;
        return .{ .loc = p.loc, .data = .{ .constructor = .{ .name = name, .args = args, .bit_size = size } } };
    }
    fn expr(inst: *Instance, c: *Check, e: Expr) Error!Expr {
        const loc = e.loc;
        switch (e.data) {
            .unsafe_block => |x| return inst.expr(c, x),
            .int, .float, .string => return e,
            .name, .lambda => {
                const use = inst.f.uses.get(e) orelse return e;
                if (use.target != null and use.target.?.decl.constant) {
                    const sig = try c.substitute(use.sig, &inst.sub, true);
                    return c.node(loc, .{ .call = .{ .name = try inst.callee(c, loc, e.data.name, use, sig), .args = &.{} } });
                }
                if (use.generic_ctor and use.sig.args.len == 1) {
                    const t = try c.substitute(use.sig.result(), &inst.sub, true);
                    return c.node(loc, .{ .name = try c.ctorRef(loc, e.data.name, t) });
                }
                return inst.closure(c, e, use);
            },
            .call => |x| {
                const use = inst.f.uses.get(e).?;
                if (use.returned_pipe) |block| return inst.expr(c, block);
                const sig = try c.substitute(use.sig, &inst.sub, true);
                if (use.target) |target| {
                    const path = c.mods[target.mod].path;
                    if (eq(path, "<flint/dict>") and eq(target.decl.name, "get")) dict: {
                        const text = try schema(c, sig.args[1], inst.sourceLoc(loc));
                        // The runtime compares only keys without fields.
                        if (text.len != 1) break :dict;
                        const dict = try inst.expr(c, x.args[0]);
                        const key = try inst.expr(c, x.args[1]);
                        const layout = try c.node(loc, .{ .string = text });
                        return c.node(loc, .{ .call = .{
                            .name = "dict_get$",
                            .args = try c.a.dupe(Expr, &.{ dict, key, layout }),
                            .intrinsic_result = try c.ref(loc, sig.result()),
                        } });
                    }
                    if (eq(path, "<flint/string>") and eq(target.decl.name, "append")) {
                        const args = try c.a.alloc(Expr, x.args.len);
                        for (x.args, args) |arg, *out| out.* = try inst.expr(c, arg);
                        return c.node(loc, .{ .call = .{ .name = "concat$", .args = args } });
                    }
                    if ((eq(path, "<flint/result>") or eq(path, "<flint/option>")) and !std.mem.startsWith(u8, c.mods[inst.f.mod].name, "flint/")) {
                        if (try inst.chain(c, e, sig, target, eq(path, "<flint/option>"))) |fused| return fused;
                    }
                    if ((eq(target.decl.name, "fold") or eq(target.decl.name, "map_reduce")) and
                        eq(c.mods[target.mod].path, "<flint/list>") and !std.mem.startsWith(u8, c.mods[inst.f.mod].name, "flint/"))
                    {
                        if (try inst.fold(c, e, sig)) |worker| return worker;
                    }
                }
                if (use.projection) |p| return c.node(loc, .{ .call = .{
                    .name = try c.ctorRef(loc, p.constructor, sig),
                    .projection = .{ .index = p.index, .check_tag = p.check_tag },
                    .args = try c.a.dupe(Expr, &.{try inst.expr(c, x.args[0])}),
                } });
                if (use.update_base) |ty| {
                    const base = try inst.expr(c, x.args[0]);
                    const check_tag = c.data.get(ty.name).?.decl.variants.len > 1;
                    const source = try c.ctorRef(loc, x.name, try c.substitute(ty, &inst.sub, true));
                    const receiver = try c.a.dupe(Expr, &.{try c.node(loc, .{ .name = "0record" })});
                    const args = try c.a.alloc(Expr, x.args.len - 1);
                    for (args, x.args[1..], 0..) |*arg, field, i| {
                        arg.* = if (field.data == .name and eq(field.data.name, "inherit$"))
                            try c.node(loc, .{ .call = .{ .name = source, .projection = .{ .index = @intCast(i), .check_tag = check_tag }, .args = receiver } })
                        else
                            try inst.expr(c, field);
                    }
                    const result = try c.node(loc, .{ .call = .{ .name = try inst.callee(c, loc, x.name, use, sig), .args = args } });
                    return c.node(loc, .{ .block = try c.a.dupe(m.Statement, &.{
                        .{ .loc = loc, .binding = "0record", .value = base },
                        .{ .loc = loc, .binding = null, .value = result },
                    }) });
                }
                if (eq(x.name, "echo$") or eq(x.name, "assert$") or eq(x.name, "panic$")) {
                    const args = try c.a.alloc(Expr, 3);
                    args[0] = try inst.expr(c, x.args[0]);
                    args[1] = if (x.args.len == 2) try inst.expr(c, x.args[1]) else try c.node(loc, .{ .string = "" });
                    args[2] = try c.node(loc, .{ .string = try fmt(c.a, "{s}:{d}", .{ loc.path, loc.line }) });
                    if (eq(x.name, "echo$")) {
                        const name = "0:flint/inspect.echo_value";
                        const string = try c.atom("String");
                        const echo = try c.lookup(inst.f, loc, name, &.{});
                        const want = try c.ty("fn", &.{ sig, string, string, sig });
                        return c.node(loc, .{ .call = .{ .name = try inst.callee(c, loc, name, echo, want), .args = args } });
                    }
                    return c.node(loc, .{ .call = .{ .name = x.name, .args = args, .intrinsic_result = try c.ref(loc, sig) } });
                }
                const constant = use.target != null and use.target.?.decl.constant;
                const args = try c.a.alloc(Expr, x.args.len + @as(usize, @intFromBool(use.local or constant)));
                const name = if (use.local or constant) blk: {
                    args[0] = if (constant)
                        try c.node(loc, .{ .call = .{ .name = try inst.callee(c, loc, x.name, use, sig), .args = &.{} } })
                    else
                        try c.node(loc, .{ .name = x.name });
                    const callable = if (constant) sig.result() else sig;
                    break :blk try fmt(c.a, "0:0closures.{s}", .{(try c.family(loc, callable)).apply});
                } else try inst.callee(c, loc, x.name, use, sig);
                for (x.args, args[args.len - x.args.len ..]) |v, *arg| arg.* = try inst.expr(c, v);
                return c.node(loc, .{ .call = .{ .name = name, .args = args } });
            },
            .neg => |x| return c.node(loc, .{ .neg = try inst.expr(c, x) }),
            .binary => |x| {
                var op = x;
                if (inst.f.uses.get(e)) |use| {
                    const t = try c.substitute(use.sig, &inst.sub, true);
                    if (m.primitive(t.name) == null) {
                        op.schema = .{ .layout = try schema(c, t, inst.sourceLoc(loc)), .ty = try c.ref(loc, t) };
                        _ = try c.structure(inst.f, loc, m.equality);
                    }
                }
                op.lhs = try inst.expr(c, x.lhs);
                op.rhs = try inst.expr(c, x.rhs);
                return c.node(loc, .{ .binary = op });
            },
            .match => |x| {
                const value = try inst.expr(c, x.value);
                const arms = try c.a.dupe(m.Arm, x.arms);
                for (x.arms, arms) |*original, *arm| {
                    arm.pattern = try inst.pattern(c, &original.pattern);
                    arm.body = try inst.expr(c, arm.body);
                }
                return c.node(loc, .{ .match = .{ .value = value, .arms = arms } });
            },
            .block => |stmts| {
                const out = try c.a.dupe(m.Statement, stmts);
                for (out) |*s| {
                    s.ty = null;
                    s.value = try inst.expr(c, s.value);
                }
                return c.node(loc, .{ .block = out });
            },
        }
    }
};

pub fn lower(a: A, d: *m.Diagnostic, modules: []const m.Module) ![]const m.Module {
    return analyze(a, d, modules, null, null);
}

// Parsed identifiers borrow distinct source slices. Retain the unification
// nodes, not a snapshot of their names before later uses constrain them.
pub const Inferred = std.AutoHashMapUnmanaged([*]const u8, Ty);

pub fn managed(types: Inferred, name: Str) bool {
    const ty = types.get(name.ptr) orelse return false;
    const t = ty.root();
    return !t.variable() and m.managed(m.primitive(t.name) orelse return true);
}

pub fn describe(a: A, types: Inferred, name: Str) !?Str {
    const t = types.get(name.ptr) orelse return null;
    var buf: List(u8) = .empty;
    try describeType(a, &buf, t, 0);
    return buf.items;
}

fn describeType(a: A, buf: *List(u8), ty: Ty, depth: usize) !void {
    if (depth > 32 or buf.items.len > 2048) return buf.appendSlice(a, "...");
    const t = ty.root();
    try buf.appendSlice(a, if (t.name.len == 0) "?" else t.displayName());
    if (t.args.len == 0) return;
    const function = eq(t.name, "fn");
    try buf.append(a, '(');
    for (t.args[0 .. t.args.len - @as(usize, @intFromBool(function))], 0..) |arg, i| {
        if (i != 0) try buf.appendSlice(a, ", ");
        try describeType(a, buf, arg, depth + 1);
    }
    try buf.append(a, ')');
    if (function) {
        try buf.appendSlice(a, " -> ");
        try describeType(a, buf, t.result(), depth + 1);
    }
}

pub fn analyze(a: A, d: *m.Diagnostic, modules: []const m.Module, inferred: ?*Inferred, focus: ?Str) ![]const m.Module {
    return run(a, d, try @import("declarations.zig").resolve(a, d, modules), inferred, focus, null, null, null);
}

pub fn lowerResolved(a: A, d: *m.Diagnostic, modules: []const m.Module) ![]const m.Module {
    return run(a, d, modules, null, null, null, null, null);
}

/// Lint facts come from inference, which visits each source body once
/// regardless of how many callers or specializations later use it.
pub fn lowerLint(a: A, d: *m.Diagnostic, modules: []const m.Module, facts: *LintFacts) ![]const m.Module {
    return run(a, d, modules, null, null, null, null, facts);
}

pub const LintFacts = struct {
    discarded: List(Discard) = .empty,
    wildcards: List(Wildcard) = .empty,
    signatures: List(Signature) = .empty,
    // update names the standard library function, such as "dict.insert".
    pub const Discard = struct { loc: Loc, result: bool, update: Str = "" };
    pub const Wildcard = struct { loc: Loc, type_name: Str, constructor: Str, fields: usize };
    // Spellings are null when the inferred type cannot be written in scope.
    pub const Signature = struct { loc: Loc, params: []const Param, result: ?Str };
    pub const Param = struct { loc: Loc, ty: ?Str };
};

fn run(a: A, d: *m.Diagnostic, source: []const m.Module, inferred: ?*Inferred, focus: ?Str, editor: ?*Editor, reuse: ?[]const bool, facts: ?*LintFacts) ![]const m.Module {
    std.debug.assert(focus == null or inferred != null);
    d.issues.clearRetainingCapacity();
    d.resetCurrent();
    // DESIGN §17: give each task.await its failure exit before inference.
    const modules = try @import("task_await.zig").rewrite(a, d, source);
    var c = Check{ .a = a, .d = d, .mods = modules, .scopes = try a.alloc(Scope, modules.len), .inferred = inferred, .lint = facts, .reuse = reuse };
    const out = try a.alloc(m.Module, modules.len + 1);
    var functions: List(*Function) = .empty;
    for (modules, c.scopes, 0..) |mod, *scope, i| {
        scope.* = .{};
        out[i] = mod;
        // Allocate all nominal schemes before resolving any field, as in
        // sema.lower. Source names must be unique even for unused schemes.
        for (mod.types) |t| {
            const name = try fmt(a, "0:{s}.{s}", .{ mod.name, t.name });
            if (c.data.get(name)) |old| {
                d.original = old.decl.loc;
                try c.recordError(d.fail(t.loc, "duplicate type '{s}'", .{t.name}));
                continue;
            }
            if (collection(t.name) != null or m.primitive(t.name) != null or eq(t.name, "Result")) {
                try c.recordError(d.fail(t.loc, "duplicate type '{s}'", .{t.name}));
                continue;
            }
            const params = try a.alloc(Ty, t.params.len);
            var dup_param = false;
            for (t.params, params, 0..) |n, *param, j| {
                for (t.params[0..j]) |prev| if (eq(n, prev)) {
                    try c.recordError(d.fail(t.loc, "duplicate type parameter '{s}'", .{n}));
                    dup_param = true;
                };
                param.* = try c.atom(n);
                param.*.rigid = true;
            }
            if (dup_param) continue;
            const scheme = try c.ty(name, params);
            try c.data.put(a, name, .{ .mod = i, .decl = t, .scheme = scheme });
            if (params.len == 0 and t.alias == null) try c.instances.put(a, scheme, .{ .ty = scheme, .suffix = "" });
        }
    }
    for (modules, c.scopes, 0..) |mod, *scope, i| {
        for (mod.types) |t| {
            const data = c.data.get(try fmt(a, "0:{s}.{s}", .{ mod.name, t.name })) orelse continue;
            const result = data.scheme;
            if (t.alias) |r| _ = c.annotation(i, null, result.args, r) catch |err| {
                try c.recordError(err);
            };
            for (t.variants) |v| {
                if (!constructor(v.name)) {
                    try c.recordError(d.fail(v.loc, "variant names must start with an uppercase letter", .{}));
                    continue;
                }
                if (v.fields.len > 64) {
                    try c.recordError(d.fail(v.loc, "at most 64 fields per variant", .{}));
                    continue;
                }
                if (scope.values.get(v.name)) |old| {
                    d.original = old.loc;
                    try c.recordError(d.fail(v.loc, "duplicate declaration '{s}'", .{v.name}));
                    continue;
                }
                var reserved = false;
                for ([_]Str{ "Ok", "Error", "True", "False", "Nil" }) |n| if (eq(n, v.name)) {
                    try c.recordError(d.fail(v.loc, "duplicate declaration '{s}'", .{v.name}));
                    reserved = true;
                    break;
                };
                if (reserved) continue;
                const args = try a.alloc(Ty, v.fields.len + 1);
                for (v.fields, 0..) |field, j| args[j] = c.annotation(i, null, result.args, field) catch |err| blk: {
                    try c.recordError(err);
                    break :blk try c.poison();
                };
                args[v.fields.len] = result;
                try scope.values.put(a, v.name, .{ .loc = v.loc, .sig = try c.ty("fn", args), .public = t.constructorsPublic() });
            }
        }
        for (mod.functions, 0..) |decl, j| {
            if (constructor(decl.name)) {
                try c.recordError(d.fail(decl.loc, "function names cannot start with an uppercase letter", .{}));
                continue;
            }
            if (scope.values.get(decl.name)) |old| {
                d.original = old.loc;
                try c.recordError(d.fail(decl.loc, "duplicate declaration '{s}'", .{decl.name}));
                continue;
            }
            const f = try a.create(Function);
            f.* = .{ .mod = i, .decl = decl, .sig = undefined };
            f.sig = try c.signature(f, decl.params, decl.result);
            if (editor) |base| {
                f.polymorphic = f.sig.generic();
                if (reuse) |mask| {
                    if (mask[i]) f.cached = base.entries[i].plans[j];
                } else if (!f.polymorphic) f.save = &base.entries[i].plans[j];
            }
            if (inferred) |types| try types.put(a, decl.name.ptr, f.sig.result());
            try scope.values.put(a, decl.name, .{ .loc = decl.loc, .sig = f.sig, .public = decl.public, .target = f });
            try functions.append(a, f);
        }
    }
    c.checkGrowth() catch |err| {
        try c.recordError(err);
    };
    // A document query needs imported signatures, not a check of every
    // dependency body. lookup still follows generic callees on demand.
    for (functions.items) |f| {
        if (focus) |name| if (!eq(modules[f.mod].name, name)) continue;
        if (!f.done) c.infer(f) catch |err| {
            try c.recordError(err);
            try c.unwindFailed(f);
        };
        // A C ABI cannot depend on which Flint callers happen to exist,
        // or on the Nil witness used for unused generic definitions.
        if (f.decl.export_name != null and f.sig.generic() and !c.d.hasIssues())
            try c.recordError(d.fail(f.decl.loc, "C exports require a concrete signature", .{}));
    }
    if (c.d.hasIssues()) return c.d.finishIssues();
    if (c.lint) |collected| try c.lintFacts(collected, functions.items);
    if (inferred != null) return modules;
    // The process provides no type context for main's result (e.g. []).
    // Reserve the unmangled symbol before any typed caller requests it.
    for (functions.items) |f| if (eq(f.decl.name, "main") and eq(modules[f.mod].name, "main") and f.sig.generic()) {
        var sub: Sub = .empty;
        _ = try c.instance(f, try c.substitute(f.sig, &sub, true), f.decl.loc);
    };
    // Enqueue before expanding, so recursive calls reuse their own instance.
    // Check otherwise unused definitions too (including match coverage).
    // Flint ships and tests the standard library, so a build expands only
    // the parts that it reaches. An editor keeps a plan for every body.
    var next: usize = 0;
    for ([_]bool{ false, true }) |generic| {
        for (functions.items) |f| if (f.instances.items.len == 0 and f.sig.generic() == generic) {
            if (editor == null and std.mem.startsWith(u8, modules[f.mod].path, "<flint/")) continue;
            // Task primitives have no Flint body to check. Creating dummy
            // Nil instances would emit an unused dispatcher per operation.
            if (generic and eq(modules[f.mod].path, "<flint/task>")) continue;
            if (generic and m.actorPrimitive(modules[f.mod].path, f.decl.name)) continue;
            if (generic and m.supervisorPrimitive(modules[f.mod].path, f.decl.name)) continue;
            if (generic and std.mem.startsWith(u8, f.decl.name, "chan_") and (eq(modules[f.mod].path, "<flint/channel>") or eq(modules[f.mod].path, "<flint/select>"))) continue;
            var sub: Sub = .empty;
            _ = try c.instance(f, try c.substitute(f.sig, &sub, true), f.decl.loc);
        };
        while (next < c.work.items.len) : (next += 1) {
            var inst = c.work.items[next];
            const f = inst.f;
            if (f.cached) |plan| {
                try plan.emit(&c, f.mod);
                continue;
            }
            var events: List(Event) = .empty;
            const output = &c.scopes[f.mod].output;
            const start = output.items.len;
            const types = &c.scopes[f.mod].types;
            const type_start = types.items.len;
            if (f.save != null) c.events = &events;
            defer c.events = null;
            try inst.emit(&c);
            if (f.save) |slot| {
                if (editor.?.arena.queryCapacity() > Editor.max_bytes) continue;
                const plan = Plan{ .demands = f.demands.items, .events = events.items, .output = output.items[start..], .types = types.items[type_start..] };
                slot.* = try own(editor.?.arena.allocator(), plan);
            }
        }
    }
    // A callback field can introduce an arrow whose result in turn needs
    // another data instance. Drain both queues before publishing slices.
    var dispatch: List(m.FnDecl) = .empty;
    var i: usize = 0;
    var j: usize = 0;
    while (i < c.instances.count() or j < c.families.count()) {
        while (i < c.instances.count()) : (i += 1) try c.emitData(c.instances.values()[i]);
        while (j < c.families.count()) : (j += 1) try c.families.values()[j].emit(&c, &dispatch);
    }
    for (c.scopes, 0..) |scope, k| {
        out[k].functions = scope.output.items;
        out[k].types = scope.types.items;
    }
    if (c.families.count() == 0 and c.collections.count() == 0) return out[0..modules.len];
    out[modules.len] = .{ .name = "0closures", .path = "<closures>", .imports = &.{}, .types = c.types.items, .functions = dispatch.items };
    return out;
}

test "editor replays closure, data and generic demands after earlier callers change" {
    var editor: Editor = .{};
    defer editor.clear();
    const project = @import("project.zig");
    const lib = "pub type Box(a) { Box(a) } pub fn id(x: a) -> a { x }";
    const keep = "import lib pub fn keep(x: Int) -> fn(Int) -> Int { lib.Box(x) fn(y) { lib.id(x + y) } }";
    const before = "import lib fn first() -> fn(Int) -> Int { lib.Box(1) lib.id(True) fn(x) { x } }";
    const after = "import lib fn first() -> String { lib.id(\"new\") }";
    for ([_]Str{ before, after, before }, 0..) |source, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var d: m.Diagnostic = .{ .allocator = a };
        const files: Files = &.{
            .{ .path = "src/first.fl", .text = source },
            .{ .path = "src/keep.fl", .text = keep },
            .{ .path = "src/lib.fl", .text = lib },
        };
        var mods: [3]m.Module = undefined;
        for (files, &mods) |file, *mod| mod.* = try project.parseSource(a, &d, file.path, try a.dupe(u8, file.text));
        const reuse = try editor.unchanged(a, &mods, files);
        if (i != 0) try std.testing.expect(reuse.?[1] and editor.entries[1].plans[0] != null);
        const warm = try editor.lowerChanged(a, &d, &mods, files, reuse, null);
        try std.testing.expectEqualDeep(try lower(a, &d, &mods), warm);
    }
}

test "warm lint facts match a cold check, including after a revert" {
    var editor: Editor = .{};
    defer editor.clear();
    const project = @import("project.zig");
    const lib = "pub fn noisy() -> Result(Int, Nil) { Ok(1) }";
    const other = "import lib fn other(x) { lib.noisy() x } pub fn run() -> Int { other(1) }";
    const before = "import lib pub fn main() -> Int { lib.noisy() 0 }";
    const after = "import lib pub fn main() -> Int { lib.noisy() lib.noisy() 0 }";
    const Seen = struct { path: Str, line: u32, column: u32 };
    for ([_]Str{ before, after, before }, 0..) |source, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var d: m.Diagnostic = .{ .allocator = a };
        const files: Files = &.{
            .{ .path = "src/main.fl", .text = source },
            .{ .path = "src/other.fl", .text = other },
            .{ .path = "src/lib.fl", .text = lib },
        };
        var mods: [3]m.Module = undefined;
        for (files, &mods) |file, *mod| mod.* = try project.parseSource(a, &d, file.path, try a.dupe(u8, file.text));
        const reuse = if (editor.linted) try editor.unchanged(a, &mods, files) else null;
        // The revert reuses main's facts from the saved generation too.
        if (i != 0) try std.testing.expect(reuse.?[0] == (i == 2) and reuse.?[1]);
        var warm: LintFacts = .{};
        _ = try editor.lowerChanged(a, &d, &mods, files, reuse, &warm);
        var cold: LintFacts = .{};
        _ = try lowerLint(a, &d, &mods, &cold);
        var sets: [2]List(Seen) = .{ .empty, .empty };
        for ([_]*LintFacts{ &warm, &cold }, &sets) |facts, *set| {
            for (facts.discarded.items) |x| try set.append(a, .{ .path = x.loc.path, .line = x.loc.line, .column = x.loc.column });
            for (facts.signatures.items) |x| try set.append(a, .{ .path = x.loc.path, .line = x.loc.line, .column = 1000 + x.loc.column });
            std.mem.sort(Seen, set.items, {}, struct {
                fn less(_: void, x: Seen, y: Seen) bool {
                    const o = std.mem.order(u8, x.path, y.path);
                    return o == .lt or (o == .eq and x.column < y.column);
                }
            }.less);
        }
        try std.testing.expectEqual(@as(usize, if (i == 1) 4 else 3), sets[1].items.len);
        try std.testing.expectEqualDeep(sets[1].items, sets[0].items);
    }
}

test "changed inferred public result invalidates an unchanged caller" {
    var editor: Editor = .{};
    defer editor.clear();
    const project = @import("project.zig");
    const sema = @import("sema.zig");
    var cache = @import("cache.zig").Cache.init(std.testing.io, false);
    defer cache.deinit();
    for ([_]Str{ "pub fn read() { 1 }", "pub fn read() { \"one\" }" }) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var d: m.Diagnostic = .{ .allocator = a };
        const files: Files = &.{
            .{ .path = "src/main.fl", .text = "import lib pub fn main() -> Int { lib.read() 0 }" },
            .{ .path = "src/lib.fl", .text = source },
            .{ .path = "src/other.fl", .text = "fn other() -> Int { 1 }" },
        };
        var mods: [3]m.Module = undefined;
        for (files, &mods) |file, *mod| mod.* = try project.parseSource(a, &d, file.path, file.text);
        const reuse = try editor.unchanged(a, &mods, files);
        if (reuse) |mask| try std.testing.expect(!mask[0] and mask[2]);
        const warm = try editor.lowerChanged(a, &d, &mods, files, reuse, null);
        cache.begin(a);
        const core = try sema.lowerCached(a, &d, warm, &cache);
        try std.testing.expectEqualDeep(try sema.lower(a, &d, try lower(a, &d, &mods)), core);
        try std.testing.expectEqualStrings("fl_main", cache.checks.items[0].symbol);
    }
}

test "tuple types, literals and multi-subject cases share concrete layouts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const lib = try parse(a, &d, "lib", "lib.fl",
        \\pub fn pair(x: a, y: b) -> #(a, b) { #(x, y) }
    );
    const main = try parse(a, &d, "main", "main.fl",
        \\import lib
        \\pub fn main() -> Int {
        \\  case lib.pair(1, True), #(2,), #() {
        \\    #(x, True), #(y), #() -> x + y
        \\    #(_, False), _, _ -> 0
        \\  }
        \\}
    );
    const out = try lower(a, &d, &.{ main, lib });
    _ = try @import("sema.zig").lower(a, &d, out);
    try std.testing.expectEqual(4, out[2].types.len);
}

test "opaque types expose the type but not the representation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const lib = try parse(a, &d, "lib", "lib.fl",
        \\pub opaque type Box(a) { Box(value: a) }
        \\pub fn new(x: a) -> Box(a) { Box(x) }
        \\pub fn read(x: Box(a)) -> a { x.value }
    );
    const main = try parse(a, &d, "main", "main.fl",
        \\import lib.{type Box}
        \\pub fn main() { let x: Box(Int) = lib.new(0) lib.read(x) }
    );
    _ = try lower(a, &d, &.{ main, lib });
    for ([_]Str{
        "import lib.{Box}",
        "import lib fn f() { lib.Box(1) }",
        "import lib fn f() { case lib.new(1) { lib.Box(x) -> x } }",
        "import lib fn f() { lib.new(1).value }",
        "import lib fn f() { lib.Box(..lib.new(1), value: 2) }",
    }) |source| {
        const bad = try parse(a, &d, "bad", "bad.fl", source);
        try std.testing.expectError(error.InvalidProgram, lower(a, &d, &.{ bad, lib }));
        try std.testing.expect(std.mem.find(u8, d.message, "private") != null);
    }
}

test "deprecations warn at source uses, not imports or shadowed locals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const lib = try parse(a, &d, "lib", "lib.fl",
        \\@deprecated("use Int") pub type Old = Int
        \\@deprecated("use zero") pub const n = 0
        \\@deprecated("use id") pub fn old(x) { x }
        \\fn local() { old(n) }
    );
    const main = try parse(a, &d, "main", "main.fl",
        \\import lib.{type Old, old as f, n}
        \\fn shadow(n) { n }
        \\pub fn main() -> Old { f(lib.n) }
    );
    _ = try lower(a, &d, &.{ main, lib });
    try std.testing.expectEqual(5, d.warnings.items.len);
    try std.testing.expectEqualStrings("'Old' is deprecated: use Int", d.warnings.items[0].message);
    try std.testing.expectEqualStrings("'f' is deprecated: use id", d.warnings.items[1].message);
    try std.testing.expectEqualStrings("'lib.n' is deprecated: use zero", d.warnings.items[2].message);
    try std.testing.expectEqual(3, d.warnings.items[2].loc.line);
    try std.testing.expectEqual(4, d.warnings.items[3].loc.line);
}

test "imported constructors specialize nested patterns, recursion and phantom results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const lib = try parse(a, &d, "lib/tree", "tree.fl",
        \\pub type Tree(a) { Leaf(a) Fork(Tree(a), Tree(a)) }
        \\pub type Token(a) { Token }
        \\pub fn first(t: Tree(a)) -> a { case t { Leaf(x) -> x Fork(l, _) -> first(l) } }
    );
    const main = try parse(a, &d, "main", "main.fl",
        \\import lib/tree
        \\type Tags { Tags(tree.Token(Int), tree.Token(String)) }
        \\fn tag(t: tree.Token(Int)) { case t { tree.Token -> 1 } }
        \\pub fn main() -> Int {
        \\  Tags(tree.Token, tree.Token)
        \\  tree.first(tree.Leaf("s"))
        \\  let leaf = tree.Leaf
        \\  case tree.Fork(leaf(2), tree.Leaf(3)) {
        \\    tree.Fork(tree.Leaf(x), r) -> x + tree.first(r) + tag(tree.Token)
        \\    _ -> 0
        \\  }
        \\}
    );
    const out = try lower(a, &d, &.{ main, lib });
    const p = try @import("sema.zig").lower(a, &d, out);
    try std.testing.expectEqual(4, out[1].types.len);
    const tags = p.types[5].variants[0];
    try std.testing.expect(tags[0] != tags[1]);
    try std.testing.expectEqualStrings("a", lib.types[0].variants[0].fields[0].name);
}

test "alias parameters retain caller types and each hole's identity across modules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const lib = try parse(a, &d, "lib/data", "data.fl",
        \\pub type Box(a) { Box(a) }
        \\type Hidden(a) = #(Box(a), a)
        \\pub type Pair(a) = Hidden(a)
    );
    const prefix =
        \\import lib/data.{type Pair, Box as Wrap} as _
        \\type Box { Local }
        \\fn pair() -> Pair(Box) { let #(Wrap(_), _): Pair(_) = #(Wrap(Local), Local) }
        \\pub fn main() { 0 }
        \\
    ;
    const good = try parse(a, &d, "main", "main.fl", prefix);
    const out = try lower(a, &d, &.{ good, lib });
    _ = try @import("sema.zig").lower(a, &d, out);
    try std.testing.expectEqual(1, out[1].types.len);
    const bad = try parse(a, &d, "main", "main.fl", prefix ++ "fn bad() { let _: Pair(_) = #(Wrap(1), True) }");
    try std.testing.expectError(error.InvalidProgram, lower(a, &d, &.{ bad, lib }));
    try std.testing.expect(std.mem.find(u8, d.message, "type mismatch") != null);
}

test "generic declarations reject growing cycles and invalid unused schemes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const lib = try parse(a, &d, "lib", "lib.fl", "type Box(a) { Box(a) }");
    for ([_][2]Str{
        .{ "type Box(a) { Box(b) }", "unbound type variable" },
        .{ "type Box(a) { Box(a) } fn bad(x: Box) { x }", "wrong number" },
        .{ "type Box(a) { Box(Box(a, a)) }", "wrong number" },
        .{ "type Box(a) { Box(a) } type Box { Other }", "duplicate type" },
        .{ "type A(a) { Same } type B(b) { Same }", "duplicate declaration" },
        .{ "const a: Int = b const b: Int = a", "cyclic constant" },
        .{ "type A(a) = B(List(a)) type B(a) = A(a)", "cyclic type alias" },
        .{ "import lib\nfn bad(x: lib.Box(Int)) { x }", "private type" },
        .{ "import lib\nfn bad() { lib.Box(1) }", "private declaration" },
        .{ "type T(a) { T(T(List(a))) }", "expanding recursive type" },
        .{ "type A(a) { A(fn() -> B(a)) } type B(b) { B(A(Result(b, b))) }", "expanding recursive type" },
    }) |case| {
        const bad = try parse(a, &d, "main", "main.fl", case[0]);
        try std.testing.expectError(error.InvalidProgram, lower(a, &d, &.{ bad, lib }));
        try std.testing.expect(std.mem.find(u8, d.message, case[1]) != null);
    }
    const finite = try parse(a, &d, "main", "main.fl",
        \\type A(a, b) { End More(B(b, a)) }
        \\type B(a, b) { Next(A(a, b)) }
        \\fn start() -> A(Int, String) { End }
        \\pub fn main() -> Int { start() 0 }
    );
    const out = try lower(a, &d, &.{finite});
    try std.testing.expectEqual(4, out[0].types.len);
    _ = try @import("sema.zig").lower(a, &d, out);
}

test "fresh module instances, rigid signatures and monomorphic locals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const good = try parse(a, &d, "main", "main.fl",
        \\fn id(x) { x }
        \\fn apply(f, x) { f(x) }
        \\fn make(x: Int) -> fn() -> fn(Int) -> Int { fn() { fn(y) { x + y } } }
        \\pub fn main() -> Int {
        \\  let f = make(9)
        \\  apply(id, "hello")
        \\  apply(f(), id(4))
        \\}
    );
    _ = try @import("sema.zig").lower(a, &d, try lower(a, &d, &.{good}));
    for ([_]Str{
        "pub fn bad(x: a) -> a { x + 1 }",
        "pub fn bad(x: a) -> b { x }",
        "@export(c, \"bad\") pub fn bad(x) { x } fn caller() { bad(1) }",
        "fn id(x) { x } fn bad() { let f = id f(1) f(\"s\") }",
        "fn bad() { let f = fn(x) { x } f(1) f(\"s\") }",
        "fn bad(x) { bad(Ok(x)) }",
    }) |src| {
        const bad = try parse(a, &d, "main", "main.fl", src);
        try std.testing.expectError(error.InvalidProgram, lower(a, &d, &.{bad}));
        if (std.mem.find(u8, src, "let f") != null) try std.testing.expect(std.mem.find(u8, d.message, "monomorphic") != null);
    }
}

test "cached generic equality tracks variant order even when the type name is unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    var cache = @import("cache.zig").Cache.init(std.testing.io, false);
    defer cache.deinit();
    const source =
        \\fn same(x: a, y: a) -> Bool { x == y }
        \\pub fn main() { same(X(1.0), X(2.0)) 0 }
        \\
    ;
    // F and X here are constructor names, not unsupported field codes.
    for ([_]Str{ "type Tree(a) { Fork(Tree(a), Tree(a)) X(a) }", "type Tree(a) { X(a) Fork(Tree(a), Tree(a)) }" }, [_]Str{ "DFork(R0;R0;)X(G);", "DX(G)Fork(R0;R0;);" }) |decl, layout| {
        cache.begin(a);
        const main = try @import("parser.zig").parse(a, &d, "main", "main.fl", try std.mem.concat(a, u8, &.{ source, decl }));
        const structure = try @import("parser.zig").parse(a, &d, "flint/structure", "<flint/structure>", @embedFile("structure.fl"));
        const p = try @import("sema.zig").lowerCached(a, &d, try lower(a, &d, &.{ main, structure }), &cache);
        const same = p.functions[1].blocks[0];
        try std.testing.expectEqualStrings(layout, same.insts[0].op.literal);
        try std.testing.expect(std.mem.endsWith(u8, p.functions[same.insts[3].op.call.target.function].symbol, "_equal"));
    }
}

test "list patterns specialize per element type without changing cached syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const sema = @import("sema.zig");
    const lib = try parse(a, &d, "items", "items.fl",
        \\pub fn last(xs, fallback) {
        \\  case xs { [] -> fallback [x, ..rest] -> last(rest, x) }
        \\}
    );
    const main = try parse(a, &d, "main", "main.fl",
        \\import items
        \\pub fn main() {
        \\  items.last([], "empty")
        \\  case items.last([[1], []], []) { [] -> 0 [n, .._] -> n }
        \\}
    );
    var cache = @import("cache.zig").Cache.init(std.testing.io, false);
    defer cache.deinit();
    cache.begin(a);
    const p = try sema.lowerCached(a, &d, try lower(a, &d, &.{ main, lib }), &cache);
    try std.testing.expectEqual(8, p.types.len); // Five primitives and three list families.
    for (p.types[5..], 5..) |t, i| {
        try std.testing.expectEqual(0, t.variants[0].len);
        try std.testing.expectEqual(2, t.variants[1].len);
        try std.testing.expectEqual(i, t.variants[1][1]);
    }
    // Shift every nominal ID without changing the functions' contracts.
    const extra = try parse(a, &d, "extra", "extra.fl", "type Flag { Flag(Bool) }");
    const moved = try lower(a, &d, &.{ extra, main, lib });
    cache.begin(a);
    try std.testing.expectEqualDeep(try sema.lower(a, &d, moved), try sema.lowerCached(a, &d, moved, &cache));
    try std.testing.expectEqual(0, cache.checks.items.len);
}

test "countdown folds stream only proven heads and pack only private lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const list = try parse(a, &d, "flint/list", "<flint/list>",
        \\pub fn fold(xs: List(a), seed: b, step: fn(b, a) -> b) -> b {
        \\  case xs { [] -> seed [x, ..tail] -> fold(tail, step(seed, x), step) }
        \\}
    );
    const main = try parse(a, &d, "main", "main.fl",
        \\import flint/list
        \\fn safe(xs, i) { case i { 0 -> xs _ -> safe([(i - 1) % 7, ..xs], i - 1) } }
        \\fn checked(i, xs) { case i { 0 -> xs _ -> checked(i - 1, [(i + 1) % 7, ..xs]) } }
        \\fn step(a, x) { a + x }
        \\fn stream(n) { list.fold(safe([], n), 0, step) }
        \\fn packed(n) { list.fold(checked(n, []), 0, step) }
        \\fn shared(n) { let xs = safe([], n) list.fold(xs, 0, step) }
        \\fn nonempty(n) { list.fold(safe([1], n), 0, step) }
        \\fn shadow(n) { let safe = fn(xs, i) { [i, ..xs] } list.fold(safe([], n), 0, step) }
        \\pub fn main() { stream(19) + packed(19) + shared(19) + nonempty(19) + shadow(19) }
    );
    const out = try lower(a, &d, &.{ main, list });
    _ = try @import("sema.zig").lower(a, &d, out);
    var workers: usize = 0;
    for (out[0].functions) |f| {
        if (!std.mem.startsWith(u8, f.name, "0consume_")) continue;
        workers += 1;
        if (std.mem.endsWith(u8, f.name, "_stream")) {
            try std.testing.expectEqualStrings("Int", f.params[0].ty.?.name);
        } else {
            try std.testing.expect(std.mem.endsWith(u8, f.name, "_packed"));
            try std.testing.expectEqualStrings(out[0].types[0].name, f.params[0].ty.?.name);
        }
    }
    try std.testing.expectEqual(2, workers);
}

test "list constraints, element visibility and nested coverage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const lib = try parse(a, &d, "items", "items.fl", "type Hidden { Hidden }");
    for ([_]Str{
        "fn bad(xs: List) { xs }",
        "fn bad(xs: List(Int, String)) { xs }",
        "fn bad() { [1, True] }",
        "fn bad(x) { [x, ..x] }",
        "import items\nfn bad(xs: List(items.Hidden)) { xs }",
    }) |source| {
        const bad = try parse(a, &d, "main", "main.fl", source);
        try std.testing.expectError(error.InvalidProgram, lower(a, &d, &.{ bad, lib }));
    }
    const partial = try parse(a, &d, "main", "main.fl",
        \\fn unused(xs) { case xs { [] -> 0 [_] -> 1 } }
        \\pub fn main() -> Int { 0 }
    );
    try std.testing.expectError(error.InvalidProgram, @import("sema.zig").lower(a, &d, try lower(a, &d, &.{partial})));
    try std.testing.expect(std.mem.find(u8, d.message, "non-exhaustive") != null);
}

test "collection helpers specialize nested trie patterns and structural hashes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const dict = try parse(a, &d, "flint/dict", "<flint/dict>",
        \\@no_suspend fn hash(item: k) -> Int {}
        \\pub fn single(x: k, y: v) -> Dict(k, v) {
        \\  DictRoot(Entry(hash(x), x, y, Empty))
        \\}
        \\pub fn first(d: Dict(k, v), fallback: v) -> v {
        \\  case d {
        \\    DictRoot(Entry(_, _, value, Empty)) -> value
        \\    _ -> fallback
        \\  }
        \\}
    );
    const set = try parse(a, &d, "flint/set", "<flint/set>",
        \\import flint/dict
        \\fn check(d: dict.Dict(Int, Bool)) -> Dict(Int, Bool) { d }
        \\pub fn single(x: k) -> Set(k) { SetRoot(dict.single(x, True)) }
    );
    const main = try parse(a, &d, "main", "main.fl",
        \\import flint/dict.{type Dict as Map}
        \\import flint/set.{type Set}
        \\pub fn main() -> Int {
        \\  let s: set.Set(Int) = set.single(2)
        \\  let d: Map(Int, Set(Int)) = dict.single(1, s)
        \\  set.single(d)
        \\  dict.first(dict.single(#(3.0, ["key"]), ["value"]), [])
        \\  dict.first(dict.single(4, 9), 0)
        \\}
    );
    const structure = try parse(a, &d, "flint/structure", "<flint/structure>", @embedFile("structure.fl"));
    const p = try @import("sema.zig").lower(a, &d, try lower(a, &d, &.{ main, dict, set, structure }));
    for ([_]Str{ "I", "TGLS;", "MIUI" }) |layout| {
        for (p.functions) |f| {
            // A key with fields becomes a word for flint/structure to walk.
            const insts = f.blocks[0].insts;
            const at: usize = if (layout.len == 1) 0 else 1;
            if (insts.len != at + 2 or insts[at].op != .literal or !eq(insts[at].op.literal, layout)) continue;
            const target = insts[at + 1].op.call.target;
            if (at == 0) try std.testing.expectEqualStrings("fl_hash", target.foreign) else try std.testing.expect(std.mem.endsWith(u8, p.functions[target.function].symbol, "_hash"));
            break;
        } else return error.MissingHash;
    }
    for ([_]Str{
        "fn bad(x: Trie(Int, Bool)) { x }",
        "fn bad(x: Dict(Int)) { x }",
        "fn bad(x) { case x { DictRoot(_) -> 1 } }",
        "import flint/dict\nfn bad(x) { case x { dict.DictRoot(_) -> 1 } }",
        "import flint/dict\nfn bad() { dict.hash(1) }",
        "import flint/dict\nfn bad() { dict.single(fn() { 1 }, 0) }",
        "fn bad() { Empty }",
        "fn bad() { ArrayBox }",
    }) |source| {
        const bad = try parse(a, &d, "main", "main.fl", source);
        try std.testing.expectError(error.InvalidProgram, lower(a, &d, &.{ bad, dict }));
    }
}

test "opaque array instances and bodyless declarations require trusted paths and prefixes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const array = try parse(a, &d, "flint/array", "<flint/array>",
        \\@native_only @no_suspend fn array_one(x: a) -> Array(a) {}
        \\@native_only pub fn examples() -> Int { array_one(1) array_one("s") 0 }
    );
    const dict = try parse(a, &d, "flint/dict", "<flint/dict>",
        \\@native_only @no_suspend fn champ_end() -> Nil {}
        \\@native_only pub fn examples() { champ_end() }
    );
    const main = try parse(a, &d, "main", "main.fl", "import flint/array import flint/dict @native_only pub fn main() { array.examples() dict.examples() }");
    const out = try lower(a, &d, &.{ array, dict, main });
    const instances = out[0].functions[1..];
    try std.testing.expectEqual(2, instances.len);
    try std.testing.expect(std.mem.endsWith(u8, instances[0].name, "_array_one"));
    try std.testing.expect(!eq(instances[0].name, instances[1].name));
    try std.testing.expect(!eq(instances[0].result.?.name, instances[1].result.?.name));
    try std.testing.expectEqualStrings("champ_end", out[1].functions[1].name);
    for ([_]Str{ "main.fl", "<flint/dict>" }) |path| {
        const bad = try parse(a, &d, "flint/array", path, "@native_only @no_suspend fn array_one() -> Nil {}");
        try std.testing.expectError(error.InvalidProgram, lower(a, &d, &.{bad}));
    }
}
