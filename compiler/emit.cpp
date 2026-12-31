// One native module per process. Link only the native backend and pass
// pipeline, so small builds need neither the Clang driver nor its front end.
// Lattner and Adve, LLVM (CGO 2004), doi:10.1109/CGO.2004.1281665.
#include <llvm-c/Analysis.h>
#include <llvm-c/Core.h>
#include <llvm-c/IRReader.h>
#include <llvm-c/TargetMachine.h>
#include <llvm-c/Transforms/PassBuilder.h>
#include <cstdio>
#include <cstring>

int main(int argc, char **argv) {
    if (argc != 3) {
        std::fprintf(stderr, "usage: flint-llvm input.ll output.o|-\n");
        return 1;
    }
    if (LLVMInitializeNativeTarget() || LLVMInitializeNativeAsmPrinter() ||
        LLVMInitializeNativeAsmParser()) return 1;

    LLVMMemoryBufferRef input, object;
    LLVMModuleRef module;
    LLVMTargetRef target;
    char *message = nullptr;
    const char *triple = LLVMGetDefaultTargetTriple();
    if (LLVMCreateMemoryBufferWithContentsOfFile(argv[1], &input, &message) ||
        LLVMParseIRInContext(LLVMGetGlobalContext(), input, &module, &message) ||
        LLVMVerifyModule(module, LLVMReturnStatusAction, &message) ||
        LLVMGetTargetFromTriple(triple, &target, &message)) {
        std::fprintf(stderr, "%s\n", message);
        return 1;
    }
    // Match Clang's baseline CPU, never the build machine's extensions.
    const char *cpu = std::strncmp(triple, "x86_64", 6) == 0 ? "x86-64" : "generic";
    auto machine = LLVMCreateTargetMachine(target, triple, cpu, "", LLVMCodeGenLevelDefault,
                                           LLVMRelocPIC, LLVMCodeModelDefault);
    if (!machine) return 1;
    LLVMSetTarget(module, triple);
    LLVMSetModuleDataLayout(module, LLVMCreateTargetDataLayout(machine));
    if (auto error = LLVMRunPasses(module, "default<O2>", machine, LLVMCreatePassBuilderOptions())) {
        std::fprintf(stderr, "%s\n", LLVMGetErrorMessage(error));
        return 1;
    }
    // ELF emission needs a seekable buffer even when the caller uses a pipe.
    if (LLVMTargetMachineEmitToMemoryBuffer(machine, module, LLVMObjectFile, &message, &object)) {
        std::fprintf(stderr, "%s\n", message);
        return 1;
    }
    FILE *out = std::strcmp(argv[2], "-") == 0 ? stdout : std::fopen(argv[2], "wb");
    if (!out) return 1;
    const auto size = LLVMGetBufferSize(object);
    const auto written = std::fwrite(LLVMGetBufferStart(object), 1, size, out);
    return std::fclose(out) != 0 || written != size || size == 0;
}
