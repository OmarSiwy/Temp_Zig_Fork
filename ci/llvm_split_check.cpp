// Standalone API check for the code in ZigLLVMTargetMachineEmitSplit, against the installed LLVM.
#include <llvm/CodeGen/ParallelCG.h>
#include <llvm/Config/llvm-config.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Module.h>
#include <llvm/IRReader/IRReader.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Support/SourceMgr.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/TargetParser/Host.h>
#include <memory>
#include <vector>
using namespace llvm;
int main(int argc, char **argv) {
    InitializeNativeTarget(); InitializeNativeTargetAsmPrinter();
    LLVMContext ctx; SMDiagnostic err;
    auto m = parseIRFile(argv[1], err, ctx);
    if (!m) { err.print("split_check", errs()); return 1; }
    std::string triple = sys::getDefaultTargetTriple(), e;
    const Target *t = TargetRegistry::lookupTarget(triple, e);
    TargetOptions opt;
    std::unique_ptr<TargetMachine> tm(t->createTargetMachine(triple, "generic", "", opt, Reloc::PIC_, std::nullopt, CodeGenOptLevel::Aggressive));
    m->setDataLayout(tm->createDataLayout()); m->setTargetTriple(triple);
    const Target &target = tm->getTarget();
    auto factory = [&]() -> std::unique_ptr<TargetMachine> {
        return std::unique_ptr<TargetMachine>(target.createTargetMachine(
#if LLVM_VERSION_MAJOR >= 21
            tm->getTargetTriple(),
#else
            tm->getTargetTriple().str(),
#endif
            tm->getTargetCPU(), tm->getTargetFeatureString(), tm->Options,
            tm->getRelocationModel(), tm->getCodeModel(), tm->getOptLevel()));
    };
    size_t n = 3;
    std::vector<std::unique_ptr<raw_fd_ostream>> streams; std::vector<raw_pwrite_stream *> ptrs;
    for (size_t i = 0; i < n; i++) {
        std::error_code EC;
        auto os = std::make_unique<raw_fd_ostream>("/tmp/part" + std::to_string(i) + ".o", EC, sys::fs::OF_None);
        if (EC) return 2;
        ptrs.push_back(os.get()); streams.push_back(std::move(os));
    }
    splitCodeGen(*m, ptrs, {}, factory, CodeGenFileType::ObjectFile, false);
    for (auto &os : streams) os->close();
    return 0;
}
