//! Direct self recursion only. As in LLVM's TailRecursionElimination.cpp,
//! replace the call and return with a back edge, never the argument evaluation.
const m = @import("model.zig");

// Verified Core and Owned CFGs are acyclic (ir.zig, order). Case arms can
// forward a result through several joins. Don't skip any work, even a drop.
pub fn isSelf(f: m.Function, index: usize, block: m.Block, inst: m.Inst) bool {
    if (inst.op != .call or inst.op.call.target != .function or inst.op.call.target.function != index) return false;
    var result = inst.out.?;
    if (block.insts[block.insts.len - 1].out != result) return false;
    var term = block.term;
    while (term == .jump) {
        const edge = term.jump;
        const next = f.blocks[edge.block];
        if (next.insts.len != 0) return false;
        for (edge.args, next.params) |src, dst| {
            if (src == result) {
                result = dst;
                break;
            }
        }
        term = next.term;
    }
    return term == .ret and term.ret == result;
}
