// One native module per process. Link only the native backend and pass
// pipeline, so small builds need neither the Clang driver nor its front end.
// Lattner and Adve, LLVM (CGO 2004), doi:10.1109/CGO.2004.1281665.
#include <llvm-c/Analysis.h>
#include <llvm-c/Core.h>
#include <llvm-c/IRReader.h>
#include <llvm-c/TargetMachine.h>
#include <llvm-c/Transforms/PassBuilder.h>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <sys/stat.h>
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#ifndef S_ISREG
#define S_ISREG(mode) (((mode) & _S_IFMT) == _S_IFREG)
#endif
#endif

// Report an LLVM failure and release its message, which may be null.
static int fail(const char *what, char *&message) {
    std::fprintf(stderr, "flint-llvm: %s: %s\n", what, message ? message : "unknown error");
    LLVMDisposeMessage(message);
    message = nullptr;
    return 1;
}

int main(int argc, char **argv) {
    if (argc != 3) {
        std::fprintf(stderr, "usage: flint-llvm input.ll output.o|-\n");
        return 1;
    }
    if (LLVMInitializeNativeTarget() || LLVMInitializeNativeAsmPrinter() ||
        LLVMInitializeNativeAsmParser()) {
        std::fprintf(stderr, "flint-llvm: no native LLVM target\n");
        return 1;
    }

    LLVMMemoryBufferRef input, object;
    LLVMModuleRef module;
    LLVMTargetRef target;
    char *message = nullptr;
    char *triple = LLVMGetDefaultTargetTriple();
    if (LLVMCreateMemoryBufferWithContentsOfFile(argv[1], &input, &message)) return fail(argv[1], message);
    // The parser takes ownership of input, even when it fails.
    if (LLVMParseIRInContext(LLVMGetGlobalContext(), input, &module, &message)) return fail(argv[1], message);
    if (LLVMGetTargetFromTriple(triple, &target, &message)) return fail(triple, message);
    // Match Clang's baseline CPU, never the build machine's extensions.
    const char *cpu = std::strncmp(triple, "x86_64", 6) == 0 ? "x86-64" : "generic";
    // COFF has no PIC model: Clang uses the default (static) model there.
#ifdef _WIN32
    const auto reloc = LLVMRelocDefault;
#else
    const auto reloc = LLVMRelocPIC;
#endif
    auto machine = LLVMCreateTargetMachine(target, triple, cpu, "", LLVMCodeGenLevelDefault,
                                           reloc, LLVMCodeModelDefault);
    if (!machine) {
        std::fprintf(stderr, "flint-llvm: cannot create a target machine for %s\n", triple);
        return 1;
    }
    // Verify the module that codegen will see: the layout decides type
    // sizes and alignment, and the verifier checks attributes against it.
    LLVMSetTarget(module, triple);
    LLVMTargetDataRef layout = LLVMCreateTargetDataLayout(machine);
    LLVMSetModuleDataLayout(module, layout);
    LLVMDisposeTargetData(layout);
    // The verifier returns a message even on success.
    if (LLVMVerifyModule(module, LLVMReturnStatusAction, &message)) return fail("invalid module", message);
    LLVMDisposeMessage(message);
    message = nullptr;
    auto options = LLVMCreatePassBuilderOptions();
    if (auto error = LLVMRunPasses(module, "default<O2>", machine, options)) {
        message = LLVMGetErrorMessage(error);
        std::fprintf(stderr, "flint-llvm: optimization failed: %s\n", message ? message : "unknown error");
        LLVMDisposeErrorMessage(message);
        return 1;
    }
    LLVMDisposePassBuilderOptions(options);
    // ELF emission needs a seekable buffer even when the caller uses a pipe.
    if (LLVMTargetMachineEmitToMemoryBuffer(machine, module, LLVMObjectFile, &message, &object))
        return fail("code generation failed", message);

    const bool piped = std::strcmp(argv[2], "-") == 0;
#ifdef _WIN32
    // Text-mode stdout would turn each 0x0A byte of the object into CR LF.
    if (piped) _setmode(_fileno(stdout), _O_BINARY);
#endif
    FILE *out = piped ? stdout : std::fopen(argv[2], "wb");
    if (!out) {
        std::fprintf(stderr, "flint-llvm: %s: %s\n", argv[2], std::strerror(errno));
        return 1;
    }
    // Remove only a file we wrote, never a device such as /dev/full.
    struct stat st;
    const bool regular = !piped && fstat(fileno(out), &st) == 0 && S_ISREG(st.st_mode);
    const auto size = LLVMGetBufferSize(object);
    errno = 0;
    const auto written = std::fwrite(LLVMGetBufferStart(object), 1, size, out);
    int error = written == size ? 0 : errno ? errno : EIO;
    // Leave stdout open: the C runtime still flushes and closes it at exit.
    if ((piped ? std::fflush(out) : std::fclose(out)) != 0 && !error) error = errno ? errno : EIO;
    if (error || size == 0) {
        std::fprintf(stderr, "flint-llvm: %s: %s\n", argv[2], error ? std::strerror(error) : "empty object file");
        // Never leave a truncated object for a later link to pick up.
        if (regular) std::remove(argv[2]);
        return 1;
    }
    LLVMDisposeMemoryBuffer(object);
    LLVMDisposeMessage(triple);
    return 0;
}
