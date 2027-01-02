// Native companion to src/llvm_backend.zig and compiler/src/link.fl. Keep
// LLVM's intermediate modules in memory; leave target code and cache keys
// to Clang and LLD (Johnson et al., doi:10.1109/CGO.2017.7863733).
#include <llvm/Analysis/ModuleSummaryAnalysis.h>
#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/Config/llvm-config.h>
#include <llvm/IR/Verifier.h>
#include <llvm/IRReader/IRReader.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Support/SourceMgr.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/TargetParser/Host.h>
#include <llvm/Transforms/IPO/AlwaysInliner.h>
#include <llvm/Transforms/IPO/ExtractGV.h>
#include <llvm/Transforms/IPO/StripDeadPrototypes.h>
#include <llvm/Transforms/IPO/StripSymbols.h>
#include <llvm/Transforms/Utils/Cloning.h>
#include <llvm/Transforms/Utils/SplitModule.h>
#if __has_include(<llvm/Transforms/Utils/AssignGUID.h>)
#include <llvm/Transforms/Utils/AssignGUID.h>
#define FLINT_ASSIGN_GUID 1
#endif

using namespace llvm;

static bool writeModule(StringRef path, Module &module, const ModuleSummaryIndex *index) {
    std::error_code error;
    raw_fd_ostream out(path, error);
    if (error) {
        errs() << path << ": " << error.message() << '\n';
        return false;
    }
    WriteBitcodeToFile(module, out, false, index, index != nullptr);
    out.close();
    if (!out.has_error()) return true;
    errs() << path << ": " << out.error().message() << '\n';
    out.clear_error();
    return false;
}

int main(int argc, char **argv) {
    if (argc != 4) {
        errs() << "usage: flint-thinlto INPUT DATA.bc PART_PREFIX\n";
        return 1;
    }
    LLVMContext context;
    SMDiagnostic diagnostic;
    auto module = parseIRFile(argv[1], diagnostic, context);
    if (!module) {
        diagnostic.print(argv[0], errs());
        return 1;
    }
    // Both callers emit textual IR without a data layout. LLD needs it in
    // the summaries, before it chooses a target for native code generation.
    if (InitializeNativeTarget()) return 1;
    if (module->getTargetTriple().empty())
#if LLVM_VERSION_MAJOR >= 21
        module->setTargetTriple(Triple(sys::getDefaultTargetTriple()));
#else
        module->setTargetTriple(sys::getDefaultTargetTriple());
#endif
    std::string error;
    auto target = TargetRegistry::lookupTarget(module->getTargetTriple(), error);
    if (!target) {
        errs() << error << '\n';
        return 1;
    }
    std::unique_ptr<TargetMachine> machine(target->createTargetMachine(
        module->getTargetTriple(), "", "", TargetOptions(), Reloc::PIC_));
    if (!machine) return 1;
    module->setDataLayout(machine->createDataLayout());
    if (verifyModule(*module, &errs())) return 1;

    LoopAnalysisManager loops;
    FunctionAnalysisManager functions;
    CGSCCAnalysisManager sccs;
    ModuleAnalysisManager modules;
    PassBuilder builder;
    builder.registerModuleAnalyses(modules);
    builder.registerCGSCCAnalyses(sccs);
    builder.registerFunctionAnalyses(functions);
    builder.registerLoopAnalyses(loops);
    builder.crossRegisterProxies(loops, functions, sccs, modules);

    // llvm-extract promotes private names to hidden symbols. Do this before
    // cloning so a closure's function pointer resolves across the two objects.
    std::vector<GlobalValue *> none;
    ExtractGVPass(none, true).run(*module, modules);
    {
        ValueToValueMapTy map;
        auto data = CloneModule(*module, map, [](const GlobalValue *v) { return !isa<Function>(v); });
        StripDeadPrototypesPass().run(*data, modules);
        if (!writeModule(argv[2], *data, nullptr)) return 1;
    }
    for (auto &global : module->globals()) global.setInitializer(nullptr);

    // Discard local numbering only after promotion. The stable function
    // names determine the split, while instruction IDs must not affect hits.
    ModulePassManager prepare;
    prepare.addPass(StripDeadPrototypesPass());
    prepare.addPass(StripSymbolsPass());
    prepare.addPass(AlwaysInlinerPass());
    prepare.run(*module, modules);

    unsigned part = 0;
    bool ok = true;
    SplitModule(*module, 4, [&](std::unique_ptr<Module> unit) {
        if (!ok) return;
        StripDeadPrototypesPass().run(*unit, modules);
#ifdef FLINT_ASSIGN_GUID
        // Newer LLVM reads GUIDs from metadata that this pass attaches.
        AssignGUIDPass().run(*unit, modules);
#endif
        auto &index = modules.getResult<ModuleSummaryIndexAnalysis>(*unit);
        ok = writeModule(argv[3] + std::to_string(part++) + ".o", *unit, &index);
        // The next clone can reuse the same module and function addresses.
        modules.clear();
        sccs.clear();
        functions.clear();
        loops.clear();
    });
    return ok && part == 4 ? 0 : 1;
}
