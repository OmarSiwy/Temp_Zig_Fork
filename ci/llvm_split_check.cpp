// Standalone API check for the code in ZigLLVMTargetMachineEmitSplit, against the installed LLVM.
// Writes part0.o to part2.o in the current directory.
#include <llvm/ADT/SmallString.h>
#include <llvm/Bitcode/BitcodeReader.h>
#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Module.h>
#include <llvm/IRReader/IRReader.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Support/SourceMgr.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/Support/ThreadPool.h>
#include <llvm/Transforms/Utils/SplitModule.h>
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
    std::string e;
    Triple triple(sys::getDefaultTargetTriple());
    const Target *t = TargetRegistry::lookupTarget(triple, e);
    TargetOptions opt;
    std::unique_ptr<TargetMachine> tm(t->createTargetMachine(triple, "generic", "", opt, Reloc::PIC_, std::nullopt, CodeGenOptLevel::Aggressive));
    m->setDataLayout(tm->createDataLayout()); m->setTargetTriple(triple);
    size_t n = 3, next_part = 0;
    {
        DefaultThreadPool pool(hardware_concurrency(n));
        SplitModule(*m, n, [&](std::unique_ptr<Module> part) {
            auto bc = std::make_shared<SmallString<0>>();
            raw_svector_ostream bc_stream(*bc);
            WriteBitcodeToFile(*part, bc_stream);
            pool.async([&tm, i = next_part++, bc] {
                LLVMContext part_ctx;
                auto parsed = cantFail(parseBitcodeFile(MemoryBufferRef(*bc, "part"), part_ctx));
                std::unique_ptr<TargetMachine> part_tm(tm->getTarget().createTargetMachine(
                    tm->getTargetTriple(), tm->getTargetCPU(), tm->getTargetFeatureString(), tm->Options,
                    tm->getRelocationModel(), tm->getCodeModel(), tm->getOptLevel()));
                std::error_code ec;
                raw_fd_ostream os("part" + std::to_string(i) + ".o", ec, sys::fs::OF_None);
                legacy::PassManager pm;
                if (ec || part_tm->addPassesToEmitFile(pm, os, nullptr, CodeGenFileType::ObjectFile)) abort();
                pm.run(*parsed);
            });
        });
    }
    return 0;
}
