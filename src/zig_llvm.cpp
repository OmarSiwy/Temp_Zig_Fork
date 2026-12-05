/*
 * Copyright (c) 2015 Andrew Kelley
 *
 * This file is part of zig, which is MIT licensed.
 * See http://opensource.org/licenses/MIT
 */


/*
 * The point of this file is to contain all the LLVM C++ API interaction so that:
 * 1. The compile time of other files is kept under control.
 * 2. Provide a C interface to the LLVM functions we need for self-hosting purposes.
 * 3. Prevent C++ from infecting the rest of the project.
 */

#include "zig_llvm.h"

#if __GNUC__ >= 9
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Winit-list-lifetime"
#endif

#include <llvm/ADT/DenseSet.h>
#include <llvm/ADT/SmallPtrSet.h>
#include <llvm/ADT/StringMap.h>
#include <llvm/ADT/StringSet.h>
#include <llvm/Analysis/AliasAnalysis.h>
#include <llvm/Analysis/ModuleSummaryAnalysis.h>
#include <llvm/Analysis/TargetLibraryInfo.h>
#include <llvm/Analysis/TargetTransformInfo.h>
#include <llvm/Bitcode/BitcodeReader.h>
#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/IR/DebugInfoMetadata.h>
#include <llvm/IR/DiagnosticInfo.h>
#include <llvm/IR/DiagnosticPrinter.h>
#include <llvm/IR/InlineAsm.h>
#include <llvm/IR/InstIterator.h>
#include <llvm/IR/Instructions.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/Module.h>
#include <llvm/IR/OptBisect.h>
#include <llvm/IR/PassManager.h>
#include <llvm/IR/Verifier.h>
#include <llvm/InitializePasses.h>
#include <llvm/Linker/Linker.h>
#include <llvm/LTO/Config.h>
#include <llvm/LTO/LTO.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Passes/OptimizationLevel.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Passes/StandardInstrumentations.h>
#include <llvm/Object/Archive.h>
#include <llvm/Object/ArchiveWriter.h>
#include <llvm/PassRegistry.h>
#include <llvm/Support/CommandLine.h>
#include <llvm/Support/Caching.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/ThreadPool.h>
#include <llvm/Support/TimeProfiler.h>
#include <llvm/Support/Timer.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/Target/TargetOptions.h>
#include <llvm/Target/CodeGenCWrappers.h>
#include <llvm/TargetParser/SubtargetFeature.h>
#include <llvm/Transforms/IPO.h>
#include <llvm/Transforms/IPO/AlwaysInliner.h>
#include <llvm/Transforms/Instrumentation/ThreadSanitizer.h>
#include <llvm/Transforms/Instrumentation/SanitizerCoverage.h>
#include <llvm/Transforms/Scalar.h>
#include <llvm/Transforms/Utils.h>
#include <llvm/Transforms/Utils/AddDiscriminators.h>
#include <llvm/Transforms/Utils/CanonicalizeAliases.h>
#include <llvm/Transforms/Utils/NameAnonGlobals.h>
#include <llvm/Transforms/Utils/SplitModule.h>

#include <lld/Common/Driver.h>

#if __GNUC__ >= 9
#pragma GCC diagnostic pop
#endif

#include <mutex>
#include <new>
#include <tuple>

#include <stdlib.h>

using namespace llvm;

#ifndef NDEBUG
static const bool assertions_on = true;
#else
static const bool assertions_on = false;
#endif

LLVMTargetMachineRef ZigLLVMCreateTargetMachine(LLVMTargetRef T, const char *Triple,
    const char *CPU, const char *Features, LLVMCodeGenOptLevel Level, LLVMRelocMode Reloc,
    LLVMCodeModel CodeModel, bool function_sections, bool data_sections, ZigLLVMFloatABI float_abi,
    const char *abi_name, bool emulated_tls)
{
    std::optional<Reloc::Model> RM;
    switch (Reloc){
        case LLVMRelocStatic:
            RM = Reloc::Static;
            break;
        case LLVMRelocPIC:
            RM = Reloc::PIC_;
            break;
        case LLVMRelocDynamicNoPic:
            RM = Reloc::DynamicNoPIC;
            break;
        case LLVMRelocROPI:
            RM = Reloc::ROPI;
            break;
        case LLVMRelocRWPI:
            RM = Reloc::RWPI;
            break;
        case LLVMRelocROPI_RWPI:
            RM = Reloc::ROPI_RWPI;
            break;
        default:
            break;
    }

    bool JIT;
    std::optional<CodeModel::Model> CM = unwrap(CodeModel, JIT);

    CodeGenOptLevel OL;
    switch (Level) {
        case LLVMCodeGenLevelNone:
            OL = CodeGenOptLevel::None;
            break;
        case LLVMCodeGenLevelLess:
            OL = CodeGenOptLevel::Less;
            break;
        case LLVMCodeGenLevelAggressive:
            OL = CodeGenOptLevel::Aggressive;
            break;
        default:
            OL = CodeGenOptLevel::Default;
            break;
    }

    TargetOptions opt;

    opt.UseInitArray = true;
    opt.FunctionSections = function_sections;
    opt.DataSections = data_sections;
    switch (float_abi) {
        case ZigLLVMFloatABI_Default:
            opt.FloatABIType = FloatABI::Default;
            break;
        case ZigLLVMFloatABI_Soft:
            opt.FloatABIType = FloatABI::Soft;
            break;
        case ZigLLVMFloatABI_Hard:
            opt.FloatABIType = FloatABI::Hard;
            break;
    }

    if (abi_name != nullptr) {
        opt.MCOptions.ABIName = abi_name;
    }

    if (emulated_tls) {
        opt.EmulatedTLS = true;
    }

    TargetMachine *TM = reinterpret_cast<Target*>(T)->createTargetMachine(
        llvm::Triple(Triple),
        CPU,
        Features,
        opt,
        RM,
        CM,
        OL,
        JIT);

    return reinterpret_cast<LLVMTargetMachineRef>(TM);
}

namespace {
// LLVM's time profiler can provide a hierarchy view of the time spent
// in each component. It generates JSON report in Chrome's "Trace Event"
// format. So the report can be easily visualized by the Chrome browser.
struct TimeTracerRAII {
  // Granularity in ms
  unsigned TimeTraceGranularity;
  StringRef TimeTraceFile, OutputFilename;
  bool EnableTimeTrace;

  TimeTracerRAII(StringRef ProgramName, StringRef OF)
    : TimeTraceGranularity(500U),
      TimeTraceFile(std::getenv("ZIG_LLVM_TIME_TRACE_FILE")),
      OutputFilename(OF),
      EnableTimeTrace(!TimeTraceFile.empty()) {
    if (EnableTimeTrace) {
      if (const char *G = std::getenv("ZIG_LLVM_TIME_TRACE_GRANULARITY"))
        TimeTraceGranularity = (unsigned)std::atoi(G);

      llvm::timeTraceProfilerInitialize(TimeTraceGranularity, ProgramName);
    }
  }

  ~TimeTracerRAII() {
    if (EnableTimeTrace) {
      if (auto E = llvm::timeTraceProfilerWrite(TimeTraceFile, OutputFilename)) {
        handleAllErrors(std::move(E), [&](const StringError &SE) {
          errs() << SE.getMessage() << "\n";
        });
        return;
      }
      timeTraceProfilerCleanup();
    }
  }
};
} // end anonymous namespace

static SanitizerCoverageOptions getSanCovOptions(ZigLLVMCoverageOptions z) {
    SanitizerCoverageOptions o;
    o.CoverageType = (SanitizerCoverageOptions::Type)z.CoverageType;
    o.IndirectCalls = z.IndirectCalls;
    o.TraceBB = z.TraceBB;
    o.TraceCmp = z.TraceCmp;
    o.TraceDiv = z.TraceDiv;
    o.TraceGep = z.TraceGep;
    o.Use8bitCounters = z.Use8bitCounters;
    o.TracePC = z.TracePC;
    o.TracePCGuard = z.TracePCGuard;
    o.Inline8bitCounters = z.Inline8bitCounters;
    o.InlineBoolFlag = z.InlineBoolFlag;
    o.PCTable = z.PCTable;
    o.NoPrune = z.NoPrune;
    o.StackDepth = z.StackDepth;
    o.TraceLoads = z.TraceLoads;
    o.TraceStores = z.TraceStores;
    o.CollectControlFlow = z.CollectControlFlow;
    return o;
}

ZIG_EXTERN_C bool ZigLLVMTargetMachineEmitToFile(LLVMTargetMachineRef targ_machine_ref, LLVMModuleRef module_ref,
    char **error_message, const ZigLLVMEmitOptions *options)
{
    // A global of LLVM. Several modules can be emitted at the same time (issue #9), but then no time
    // report is wanted, and nothing writes here.
    const bool time_passes = options->time_report_out != nullptr;
    if (TimePassesIsEnabled != time_passes) TimePassesIsEnabled = time_passes;

    raw_fd_ostream *dest_asm_ptr = nullptr;
    raw_fd_ostream *dest_bin_ptr = nullptr;
    raw_fd_ostream *dest_bitcode_ptr = nullptr;

    if (options->asm_filename) {
        std::error_code EC;
        dest_asm_ptr = new(std::nothrow) raw_fd_ostream(options->asm_filename, EC, sys::fs::OF_None);
        if (EC) {
            *error_message = strdup((const char *)StringRef(EC.message()).bytes_begin());
            return true;
        }
    }
    if (options->bin_filename) {
        std::error_code EC;
        dest_bin_ptr = new(std::nothrow) raw_fd_ostream(options->bin_filename, EC, sys::fs::OF_None);
        if (EC) {
            *error_message = strdup((const char *)StringRef(EC.message()).bytes_begin());
            return true;
        }
    }
    if (options->bitcode_filename) {
        std::error_code EC;
        dest_bitcode_ptr = new(std::nothrow) raw_fd_ostream(options->bitcode_filename, EC, sys::fs::OF_None);
        if (EC) {
            *error_message = strdup((const char *)StringRef(EC.message()).bytes_begin());
            return true;
        }
    }

    std::unique_ptr<raw_fd_ostream> dest_asm(dest_asm_ptr),
                                    dest_bin(dest_bin_ptr),
                                    dest_bitcode(dest_bitcode_ptr);


    auto PID = sys::Process::getProcessId();
    std::string ProcName = "zig-";
    ProcName += std::to_string(PID);
    TimeTracerRAII TimeTracer(ProcName,
                              options->bin_filename? options->bin_filename : options->asm_filename);

    TargetMachine &target_machine = *reinterpret_cast<TargetMachine*>(targ_machine_ref);

    if (options->allow_fast_isel) {
        target_machine.setO0WantsFastISel(true);
    } else {
        target_machine.setFastISel(false);
    }

    if (!options->allow_machine_outliner) {
        target_machine.setMachineOutliner(false);
    }

    Module &llvm_module = *unwrap(module_ref);

    // Pipeline configurations
    PipelineTuningOptions pipeline_opts;
    pipeline_opts.LoopUnrolling = !options->is_debug;
    pipeline_opts.SLPVectorization = !options->is_debug;
    pipeline_opts.LoopVectorization = false; // https://github.com/llvm/llvm-project/issues/186922
    pipeline_opts.LoopInterleaving = !options->is_debug;
    pipeline_opts.MergeFunctions = !options->is_debug;

    // Instrumentations
    PassInstrumentationCallbacks instr_callbacks;
    StandardInstrumentations std_instrumentations(llvm_module.getContext(), false);
    std_instrumentations.registerCallbacks(instr_callbacks);

    std::optional<PGOOptions> opt_pgo_options = {};
    PassBuilder pass_builder(&target_machine, pipeline_opts,
                             opt_pgo_options, &instr_callbacks);

    LoopAnalysisManager loop_am;
    FunctionAnalysisManager function_am;
    CGSCCAnalysisManager cgscc_am;
    ModuleAnalysisManager module_am;

    // Register the AA manager first so that our version is the one used
    function_am.registerPass([&] {
      return pass_builder.buildDefaultAAPipeline();
    });

    Triple target_triple(llvm_module.getTargetTriple());
    auto tlii = std::make_unique<TargetLibraryInfoImpl>(target_triple);
    function_am.registerPass([&] { return TargetLibraryAnalysis(*tlii); });

    // Initialize the AnalysisManagers
    pass_builder.registerModuleAnalyses(module_am);
    pass_builder.registerCGSCCAnalyses(cgscc_am);
    pass_builder.registerFunctionAnalyses(function_am);
    pass_builder.registerLoopAnalyses(loop_am);
    pass_builder.crossRegisterProxies(loop_am, function_am, cgscc_am, module_am);

    pass_builder.registerPipelineStartEPCallback([&](ModulePassManager &module_pm, OptimizationLevel level) {
        // Verify the input
        if (assertions_on) {
            module_pm.addPass(VerifierPass());
        }

        if (!options->is_debug) {
            module_pm.addPass(createModuleToFunctionPassAdaptor(AddDiscriminatorsPass()));
        }
    });

    const bool early_san = options->is_debug;

    pass_builder.registerOptimizerEarlyEPCallback([&](ModulePassManager &module_pm, OptimizationLevel level, ThinOrFullLTOPhase lto_phase) {
        if (early_san) {
            // Code coverage instrumentation.
            if (options->sancov) {
                module_pm.addPass(SanitizerCoveragePass(getSanCovOptions(options->coverage)));
            }

            // Thread sanitizer
            if (options->tsan) {
                module_pm.addPass(ModuleThreadSanitizerPass());
                module_pm.addPass(createModuleToFunctionPassAdaptor(ThreadSanitizerPass()));
            }
        }
    });

    pass_builder.registerOptimizerLastEPCallback([&](ModulePassManager &module_pm, OptimizationLevel level, ThinOrFullLTOPhase lto_phase) {
        if (!early_san) {
            // Code coverage instrumentation.
            if (options->sancov) {
                module_pm.addPass(SanitizerCoveragePass(getSanCovOptions(options->coverage)));
            }

            // Thread sanitizer
            if (options->tsan) {
                module_pm.addPass(ModuleThreadSanitizerPass());
                module_pm.addPass(createModuleToFunctionPassAdaptor(ThreadSanitizerPass()));
            }
        }

        // Verify the output
        if (assertions_on) {
            module_pm.addPass(VerifierPass());
        }
    });

    ModulePassManager module_pm;
    OptimizationLevel opt_level;
    // Setting up the optimization level
    if (options->is_debug)
      opt_level = OptimizationLevel::O0;
    else if (options->is_small)
      opt_level = OptimizationLevel::Oz;
    else
      opt_level = OptimizationLevel::O3;

    // Initialize the PassManager
    if (opt_level == OptimizationLevel::O0) {
      module_pm = pass_builder.buildO0DefaultPipeline(opt_level, static_cast<ThinOrFullLTOPhase>(options->lto));
    } else if (options->thin_summary) {
      module_pm = pass_builder.buildThinLTOPreLinkDefaultPipeline(opt_level);
    } else if (options->lto) {
      module_pm = pass_builder.buildLTOPreLinkDefaultPipeline(opt_level);
    } else {
      module_pm = pass_builder.buildPerModuleDefaultPipeline(opt_level);
    }

    // Unfortunately we don't have new PM for code generation
    legacy::PassManager codegen_pm;
    codegen_pm.add(
      createTargetTransformInfoWrapperPass(target_machine.getTargetIRAnalysis()));

    if (dest_bin && !options->lto) {
        if (target_machine.addPassesToEmitFile(codegen_pm, *dest_bin, nullptr, CodeGenFileType::ObjectFile)) {
            *error_message = strdup("TargetMachine can't emit an object file");
            return true;
        }
    }
    if (dest_asm) {
        if (target_machine.addPassesToEmitFile(codegen_pm, *dest_asm, nullptr, CodeGenFileType::AssemblyFile)) {
            *error_message = strdup("TargetMachine can't emit an assembly file");
            return true;
        }
    }

    // Optimization phase
    module_pm.run(llvm_module, module_am);

    // Code generation phase
    codegen_pm.run(llvm_module);

    if (options->llvm_ir_filename) {
        if (LLVMPrintModuleToFile(module_ref, options->llvm_ir_filename, error_message)) {
            return true;
        }
    }

    if (dest_bin && options->lto) {
        if (options->thin_summary) {
            // The summary is what makes this a ThinLTO module: the thin link reads nothing else. The
            // hash is what the caches of the thin backends key on. Both pre-link pipelines end by
            // naming every global, which the summary needs.
            const ModuleSummaryIndex &index = module_am.getResult<ModuleSummaryIndexAnalysis>(llvm_module);
            WriteBitcodeToFile(llvm_module, *dest_bin, /*ShouldPreserveUseListOrder=*/false, &index,
                /*GenerateHash=*/true);
        } else {
            WriteBitcodeToFile(llvm_module, *dest_bin);
        }
    }
    if (dest_bitcode) {
        WriteBitcodeToFile(llvm_module, *dest_bitcode);
    }

    // This must only happen once we know we've succeeded and will be returning `false`, because
    // this code `malloc`s memory which will become owned by the caller (in Zig code).
    if (options->time_report_out != nullptr) {
        std::string out_str;
        auto os = raw_string_ostream(out_str);
        TimerGroup::printAll(os);
        TimerGroup::clearAll();
        auto c_str = (char *)malloc(out_str.length() + 1);
        strcpy(c_str, out_str.c_str());
        *options->time_report_out = c_str;
    }
    return false;
}

// Parallel LLVM code generation (issue #9, P8, release default). The module is optimized once,
// whole, exactly as `ZigLLVMTargetMachineEmitToFile` does, so every cross-function optimization
// stays available. Only then is it split, and the parts are compiled to machine code on parallel
// threads, each with its own context and target machine. (LLVM 23 removed `llvm::splitCodeGen`, which
// did this; `SplitModule` is still there.) Internal symbols referenced across parts are made external with hidden visibility, which is safe because the
// caller only uses this for executables and shared libraries that Zig links itself.
ZIG_EXTERN_C bool ZigLLVMTargetMachineEmitSplit(LLVMTargetMachineRef targ_machine_ref, LLVMModuleRef module_ref,
    char **error_message, const ZigLLVMEmitOptions *options, const char *const *bin_filenames, size_t n,
    unsigned jobs)
{
    if (n == 0 || options->asm_filename != nullptr || options->lto) {
        *error_message = strdup("ZigLLVMTargetMachineEmitSplit: needs at least one object, no asm, no LTO");
        return true;
    }

    // 1. Optimize the whole module, and write any requested IR or bitcode, with no object output.
    ZigLLVMEmitOptions optimize_only = *options;
    optimize_only.bin_filename = nullptr;
    if (ZigLLVMTargetMachineEmitToFile(targ_machine_ref, module_ref, error_message, &optimize_only)) {
        return true;
    }

    // 2. One output stream per part.
    std::vector<std::unique_ptr<raw_fd_ostream>> streams;
    streams.reserve(n);
    for (size_t i = 0; i < n; i += 1) {
        std::error_code EC;
        auto os = std::make_unique<raw_fd_ostream>(bin_filenames[i], EC, sys::fs::OF_None);
        if (EC) {
            *error_message = strdup((const char *)StringRef(EC.message()).bytes_begin());
            return true;
        }
        streams.push_back(std::move(os));
    }

    // LLVM's pass timers are global and not thread-safe. The report covers optimization only.
    TimePassesIsEnabled = false;

    // 3. `SplitModule` makes local symbols external. Zig's own names contain a dot, but the optimizer
    // also creates locals named like C symbols (`str`), and unnamed ones. Those must not meet a symbol
    // of the same name from another linker input. LLVM numbers duplicates.
    Module &llvm_module = *unwrap(module_ref);
    for (GlobalValue &gv : llvm_module.global_values()) {
        if (gv.hasLocalLinkage() && !gv.getName().contains('.')) gv.setName(gv.getName() + ".zigpart");
    }

    // 4. Split, and generate code in parallel. A context belongs to one thread, so each part moves to
    // its thread as bitcode. Each part gets a target machine configured like the caller's.
    TargetMachine &tm = *reinterpret_cast<TargetMachine*>(targ_machine_ref);
    std::vector<std::string> errors(n);
    {
        // At most `jobs` threads, which is the user's `-j`, however many parts there are. The number
        // of parts must not follow `-j`: it decides what is in each object.
        const unsigned threads = std::max<unsigned>(1, std::min<size_t>(n, jobs));
        DefaultThreadPool pool(hardware_concurrency(threads));
        size_t next_part = 0;
        SplitModule(llvm_module, n, [&](std::unique_ptr<Module> part) {
            const size_t i = next_part++;
            auto bitcode = std::make_shared<SmallString<0>>();
            raw_svector_ostream bitcode_stream(*bitcode);
            WriteBitcodeToFile(*part, bitcode_stream);
            part.reset();

            pool.async([&tm, &errors, &streams, i, bitcode = std::move(bitcode)] {
                LLVMContext context;
                auto parsed = parseBitcodeFile(MemoryBufferRef(*bitcode, "zigpart"), context);
                if (!parsed) {
                    errors[i] = toString(parsed.takeError());
                    return;
                }
                std::unique_ptr<TargetMachine> part_tm(tm.getTarget().createTargetMachine(
                    tm.getTargetTriple(), tm.getTargetCPU(), tm.getTargetFeatureString(), tm.Options,
                    tm.getRelocationModel(), tm.getCodeModel(), tm.getOptLevel()));
                // The only setting `ZigLLVMTargetMachineEmitToFile` makes that is not in `Options`.
                part_tm->setO0WantsFastISel(tm.getO0WantsFastISel());

                legacy::PassManager codegen_pm;
                codegen_pm.add(createTargetTransformInfoWrapperPass(part_tm->getTargetIRAnalysis()));
                if (part_tm->addPassesToEmitFile(codegen_pm, *streams[i], nullptr, CodeGenFileType::ObjectFile)) {
                    errors[i] = "TargetMachine can't emit an object file";
                    return;
                }
                codegen_pm.run(**parsed);
            });
        }, /*PreserveLocals=*/false);
    } // Joins the threads.

    for (const std::string &err : errors) {
        if (!err.empty()) {
            *error_message = strdup(err.c_str());
            return true;
        }
    }
    for (auto &os : streams) {
        os->close();
        if (os->has_error()) {
            *error_message = strdup(os->error().message().c_str());
            os->clear_error();
            return true;
        }
    }
    return false;
}

void ZigLLVMSetOptBisectLimit(LLVMContextRef context_ref, int limit) {
    static OptBisect opt_bisect;
    opt_bisect.setIntervals({0, limit});
    unwrap(context_ref)->setOptPassGate(opt_bisect);
}

struct ZigDiagnosticHandler : public DiagnosticHandler {
    bool BrokenDebugInfo;
    ZigDiagnosticHandler() : BrokenDebugInfo(false) {}
    bool handleDiagnostics(const DiagnosticInfo &DI) override {
        // This dyn_cast should be casting to DiagnosticInfoIgnoringInvalidDebugMetadata
        // but DiagnosticInfoIgnoringInvalidDebugMetadata is treated as DiagnosticInfoDebugMetadataVersion
        // because of a bug in LLVM (see https://github.com/ziglang/zig/issues/19161).
        // After this is fixed add an additional check for DiagnosticInfoIgnoringInvalidDebugMetadata
        // but don't remove the current one as both indicate that debug info is broken.
        if (auto *Remark = dyn_cast<DiagnosticInfoDebugMetadataVersion>(&DI)) {
            BrokenDebugInfo = true;
        }
        return false;
    }
};

void ZigLLVMEnableBrokenDebugInfoCheck(LLVMContextRef context_ref) {
    unwrap(context_ref)->setDiagnosticHandler(std::make_unique<ZigDiagnosticHandler>());
}

bool ZigLLVMGetBrokenDebugInfo(LLVMContextRef context_ref) {
    return ((const ZigDiagnosticHandler*)
        unwrap(context_ref)->getDiagHandlerPtr())->BrokenDebugInfo;
}

namespace {
// Collects the first error instead of printing it and exiting the process.
struct LinkDiagnosticHandler : public ZigDiagnosticHandler {
    std::string message;
    bool handleDiagnostics(const DiagnosticInfo &DI) override {
        ZigDiagnosticHandler::handleDiagnostics(DI);
        if (DI.getSeverity() != DS_Error) return false;
        if (message.empty()) {
            raw_string_ostream os(message);
            DiagnosticPrinterRawOStream printer(os);
            DI.print(printer);
        }
        return true;
    }
};
} // end anonymous namespace

static std::pair<StringRef, StringRef> debugGlobalKey(const Metadata *md) {
    const auto *expr = dyn_cast_or_null<DIGlobalVariableExpression>(md);
    if (expr == nullptr || expr->getVariable() == nullptr) return {};
    return {expr->getVariable()->getLinkageName(), expr->getVariable()->getName()};
}

static std::tuple<StringRef, StringRef, unsigned, uint64_t> debugEnumKey(const Metadata *md) {
    const auto *type = dyn_cast_or_null<DICompositeType>(md);
    if (type == nullptr) return {};
    return {type->getName(), type->getFilename(), type->getLine(), type->getSizeInBits()};
}

// Orders two enumerations by `debugEnumKey`, then by their enumerators (name, then value) and the
// name of their tag type, so that two different ones with equal name, file, line and size do not
// keep the order they came in. Equal in all of that, they are one node and already dropped.
static bool debugEnumLess(const Metadata *a, const Metadata *b) {
    auto key_a = debugEnumKey(a), key_b = debugEnumKey(b);
    if (key_a != key_b) return key_a < key_b;
    const auto *type_a = dyn_cast_or_null<DICompositeType>(a);
    const auto *type_b = dyn_cast_or_null<DICompositeType>(b);
    if (type_a == nullptr || type_b == nullptr) return type_a == nullptr && type_b != nullptr;
    DINodeArray elems_a = type_a->getElements(), elems_b = type_b->getElements();
    if (elems_a.size() != elems_b.size()) return elems_a.size() < elems_b.size();
    for (unsigned i = 0; i < elems_a.size(); i += 1) {
        const auto *en_a = dyn_cast_or_null<DIEnumerator>(elems_a[i]);
        const auto *en_b = dyn_cast_or_null<DIEnumerator>(elems_b[i]);
        if (en_a == nullptr || en_b == nullptr) continue;
        if (en_a->getName() != en_b->getName()) return en_a->getName() < en_b->getName();
        const APInt &val_a = en_a->getValue(), &val_b = en_b->getValue();
        if (val_a.getBitWidth() != val_b.getBitWidth()) return val_a.getBitWidth() < val_b.getBitWidth();
        if (val_a != val_b) return val_a.ult(val_b);
    }
    StringRef base_a = type_a->getBaseType() ? type_a->getBaseType()->getName() : StringRef();
    StringRef base_b = type_b->getBaseType() ? type_b->getBaseType()->getName() : StringRef();
    return base_a < base_b;
}

// A compile unit lists its global variables and its enumeration types, and the debug information is
// written in the order of those lists. Zig appends to them as the threads get to each declaration
// (`Object.debug_globals`, `Object.debug_enums`). Sorts both by content (issue #12).
//
// Global variables are listed in the order of the variables that carry them. `sortModule` has put
// those in name order already, and a symbol name is unique in the program, while the name a
// variable's description holds is not. Enumerations are ordered by `debugEnumLess`.
//
// With several parts, an update of a container type can reach a part after the type was lowered. It
// is then lowered again, and an enumeration is listed a second time. LLVM makes equal descriptions
// one node when it parses, so the second entry is the same pointer, and is dropped here.
static void sortDebugLists(Module &m) {
    // Position of each global variable description, plus one: that of the first variable carrying
    // it. 0, what `lookup` returns for a description no variable carries, sorts last.
    DenseMap<const Metadata *, unsigned> rank;
    {
        unsigned next = 1;
        SmallVector<DIGlobalVariableExpression *, 1> attached;
        for (GlobalVariable &gv : m.globals()) {
            attached.clear();
            gv.getDebugInfo(attached);
            for (DIGlobalVariableExpression *expr : attached) rank.try_emplace(expr, next++);
        }
    }
    for (DICompileUnit *unit : m.debug_compile_units()) {
        if (const MDTuple *globals = unit->getGlobalVariables().get()) {
            SmallVector<Metadata *, 0> sorted(globals->op_begin(), globals->op_end());
            // Descriptions that no variable carries (none today) go last, by `debugGlobalKey`.
            llvm::stable_sort(sorted, [&rank](const Metadata *a, const Metadata *b) {
                unsigned rank_a = rank.lookup(a), rank_b = rank.lookup(b);
                if (rank_a == 0) rank_a = UINT_MAX;
                if (rank_b == 0) rank_b = UINT_MAX;
                if (rank_a != rank_b) return rank_a < rank_b;
                return debugGlobalKey(a) < debugGlobalKey(b);
            });
            unit->replaceGlobalVariables(MDTuple::get(m.getContext(), sorted));
        }
        if (const MDTuple *enums = unit->getEnumTypes().get()) {
            SmallPtrSet<const Metadata *, 32> listed;
            SmallVector<Metadata *, 0> sorted;
            for (const MDOperand &operand : enums->operands()) {
                if (listed.insert(operand.get()).second) sorted.push_back(operand.get());
            }
            llvm::stable_sort(sorted, debugEnumLess);
            unit->replaceEnumTypes(MDTuple::get(m.getContext(), sorted));
        }
    }
}

// Puts functions, aliases and global variables into an order that depends only on the content of the module.
// The parts were filled by several threads, so their order, and that of the joined module, differs
// between runs, while the optimizer visits functions and globals in module order.
static void sortModule(Module &m) {
    m.getFunctionList().sort([](const Function &a, const Function &b) { return a.getName() < b.getName(); });

    std::vector<GlobalAlias *> aliases;
    for (GlobalAlias &alias : m.aliases()) aliases.push_back(&alias);
    llvm::sort(aliases, [](const GlobalAlias *a, const GlobalAlias *b) { return a->getName() < b->getName(); });
    for (GlobalAlias *alias : aliases) {
        m.removeAlias(alias);
        m.insertAlias(alias);
    }

    std::vector<GlobalVariable *> order;
    order.reserve(m.global_size());
    for (GlobalVariable &gv : m.globals()) {
        if (gv.hasName()) order.push_back(&gv);
    }
    llvm::sort(order, [](const GlobalVariable *a, const GlobalVariable *b) { return a->getName() < b->getName(); });
    const size_t named_len = order.size();

    // Unnamed constants (strings, mostly) follow, in the order in which the sorted globals and
    // functions mention them.
    DenseSet<const Constant *> seen;
    SmallVector<const Constant *, 32> stack;
    auto visit = [&](const Constant *root) {
        stack.push_back(root);
        while (!stack.empty()) { // ends: every constant is expanded at most once
            const Constant *c = stack.pop_back_val();
            if (isa<ConstantData>(c) || !seen.insert(c).second) continue;
            if (const auto *gv = dyn_cast<GlobalVariable>(c)) {
                if (gv->hasName()) continue; // its initializer is a root
                order.push_back(const_cast<GlobalVariable *>(gv));
                if (gv->hasInitializer()) stack.push_back(gv->getInitializer());
                continue;
            }
            if (isa<GlobalValue>(c)) continue;
            for (const Use &use : llvm::reverse(c->operands())) {
                if (const auto *operand = dyn_cast<Constant>(use.get())) stack.push_back(operand);
            }
        }
    };
    for (size_t i = 0; i < named_len; i += 1) {
        if (order[i]->hasInitializer()) visit(order[i]->getInitializer());
    }
    for (const GlobalAlias *alias : aliases) visit(alias->getAliasee());
    for (const Function &f : m) {
        for (const Instruction &inst : instructions(f)) {
            for (const Use &use : inst.operands()) {
                if (const auto *operand = dyn_cast<Constant>(use.get())) visit(operand);
            }
        }
    }

    // Unnamed constants that nothing above mentions would stay in front, in the order in which the
    // threads added them. The optimizer deletes them first, but at O0 nothing does, so delete the
    // dead ones here. One that only metadata mentions is left where it is.
    SmallVector<GlobalVariable *, 16> unvisited;
    for (GlobalVariable &gv : m.globals()) {
        if (!gv.hasName() && gv.hasLocalLinkage() && !seen.count(&gv)) unvisited.push_back(&gv);
    }
    bool erased = true;
    while (erased) { // ends: every round but the last erases a variable, and there are finitely many
        erased = false;
        for (GlobalVariable *&gv : unvisited) {
            if (gv == nullptr || gv->isUsedByMetadata()) continue;
            gv->removeDeadConstantUsers();
            if (!gv->use_empty()) continue;
            gv->eraseFromParent();
            gv = nullptr;
            erased = true;
        }
    }

    for (GlobalVariable *gv : order) {
        m.removeGlobalVariable(gv);
        m.insertGlobalVariable(gv);
    }

    sortDebugLists(m);
}

// Joins the modules of `-fllvm-parts` into one (issue #9), which is then what a single module would
// have been, except for the order of its contents: that is by name, whatever the threads did. The
// result is created in `context_ref`.
//
// With `n == 1` and `internalize == false` nothing is joined: one part is put into that order, and
// keeps the symbols that the other parts refer to.
ZIG_EXTERN_C bool ZigLLVMLinkParts(LLVMContextRef context_ref, const char *const *bitcode, const size_t *bitcode_len,
    size_t n, bool internalize, LLVMModuleRef *module_out, char **error_message)
{
    // Linking happens in a context of its own, and its result moves to the caller's as bitcode. Reading
    // it back gives every use list the order of the sorted module, and leaves garbage behind.
    SmallVector<char, 0> joined;
    {
        LLVMContext context;
        auto owned_handler = std::make_unique<LinkDiagnosticHandler>();
        LinkDiagnosticHandler &handler = *owned_handler;
        context.setDiagnosticHandler(std::move(owned_handler));

        std::unique_ptr<Module> dest;
        std::optional<Linker> linker;
        for (size_t i = 0; i < n; i += 1) {
            auto parsed = parseBitcodeFile(MemoryBufferRef(StringRef(bitcode[i], bitcode_len[i]), "zigpart"), context);
            if (!parsed) {
                *error_message = strdup(toString(parsed.takeError()).c_str());
                return true;
            }
            if (handler.BrokenDebugInfo) {
                *error_message = strdup("broken debug info");
                return true;
            }
            if (i == 0) {
                dest = std::move(*parsed);
                linker.emplace(*dest);
            } else if (linker->linkInModule(std::move(*parsed))) {
                *error_message = strdup(handler.message.empty() ? "unknown error" : handler.message.c_str());
                return true;
            }
        }
        if (!dest) {
            *error_message = strdup("no modules");
            return true;
        }

        // Functions and variables got external linkage only so that the parts could refer to each other
        // (`Object.setUnexportedLinkage`). Zig's exports are always aliases, and stay as they are.
        if (internalize) {
            for (GlobalObject &go : dest->global_objects()) {
                if (!go.isDeclaration() && go.hasExternalLinkage() && go.hasHiddenVisibility()) {
                    go.setLinkage(GlobalValue::InternalLinkage);
                }
            }
        }
        sortModule(*dest);

        raw_svector_ostream joined_stream(joined);
        WriteBitcodeToFile(*dest, joined_stream);
    }

    auto parsed = parseBitcodeFile(MemoryBufferRef(StringRef(joined.data(), joined.size()), "zigparts"), *unwrap(context_ref));
    if (!parsed) {
        *error_message = strdup(toString(parsed.takeError()).c_str());
        return true;
    }
    *module_out = wrap(parsed->release());
    return false;
}

// `-fllvm-split=thin` (issue #9). The thin link of the parts of one ZCU: read the summary of every
// part, decide what each part imports from the others and which symbols stay visible, then optimize
// and compile the parts in parallel. A linker does the same for `-flto=thin`; doing it here gives
// object files that any linker takes. `lto::LTO` is the interface LLD itself uses.
//
// `in_paths[i]` is a part written with `thin_summary`, and `out_paths[i]` receives its object file.
// `keep` holds the IR names that code outside the parts may refer to, which are Zig's exports.
// Everything else that the parts share is hidden, and becomes internal wherever no other part needs
// it. Runs on at most `jobs` threads besides the caller, which waits.
ZIG_EXTERN_C bool ZigLLVMThinLink(LLVMTargetMachineRef targ_machine_ref, const char *const *in_paths,
    const char *const *out_paths, size_t n, const char *const *keep, size_t keep_len, bool is_dyn_lib,
    bool allow_machine_outliner, unsigned jobs, char **error_message)
{
    TargetMachine &tm = *reinterpret_cast<TargetMachine*>(targ_machine_ref);
    // As in `ZigLLVMTargetMachineEmitToFile`. The setting is part of `tm.Options`, copied below.
    if (!allow_machine_outliner) tm.setMachineOutliner(false);

    // Backends report on their own threads.
    std::mutex error_mutex;
    std::string first_error;
    auto note_error = [&](const std::string &message) {
        std::lock_guard<std::mutex> lock(error_mutex);
        if (first_error.empty()) first_error = message;
    };

    // Every backend creates its own target machine from this, configured like the caller's.
    lto::Config conf;
    conf.CPU = tm.getTargetCPU().str();
    conf.MAttrs = SubtargetFeatures(tm.getTargetFeatureString()).getFeatures();
    conf.Options = tm.Options;
    conf.RelocModel = tm.getRelocationModel();
    conf.CodeModel = tm.getCodeModel();
    conf.CGOptLevel = tm.getOptLevel();
    // Only ReleaseFast and ReleaseSafe get here: Debug has nothing to import for, and ReleaseSmall
    // has one part. So the settings are those `ZigLLVMTargetMachineEmitToFile` uses outside Debug.
    conf.OptLevel = 3;
    conf.PTO.LoopUnrolling = true;
    conf.PTO.SLPVectorization = true;
    conf.PTO.LoopVectorization = false; // as in ZigLLVMTargetMachineEmitToFile: llvm issue 186922
    conf.PTO.LoopInterleaving = true;
    conf.PTO.MergeFunctions = true;
    conf.DisableVerify = !assertions_on;
    conf.DiagHandler = [&](const DiagnosticInfo &info) {
        if (info.getSeverity() != DS_Error) return;
        std::string text;
        raw_string_ostream os(text);
        DiagnosticPrinterRawOStream printer(os);
        info.print(printer);
        note_error(text);
    };

    lto::LTO thin_link(std::move(conf), lto::createInProcessThinBackend(hardware_concurrency(std::max<unsigned>(1, jobs))));

    StringSet<> kept;
    for (size_t i = 0; i < keep_len; i += 1) kept.insert(keep[i]);

    // The modules are read lazily, so the files stay mapped until the backends are done.
    std::vector<std::unique_ptr<MemoryBuffer>> buffers;
    buffers.reserve(n);
    StringMap<size_t> part_of_module;
    for (size_t i = 0; i < n; i += 1) {
        ErrorOr<std::unique_ptr<MemoryBuffer>> buffer = MemoryBuffer::getFile(in_paths[i], /*IsText=*/false,
            /*RequiresNullTerminator=*/false);
        if (!buffer) {
            *error_message = strdup(buffer.getError().message().c_str());
            return true;
        }
        buffers.push_back(std::move(*buffer));
        Expected<std::unique_ptr<lto::InputFile>> input = lto::InputFile::create(buffers.back()->getMemBufferRef());
        if (!input) {
            *error_message = strdup(toString(input.takeError()).c_str());
            return true;
        }
        part_of_module[(*input)->getName()] = i;

        // What a linker would have found out by resolving symbols. Every definition is in exactly one
        // part (`Zcu.LlvmParts`), so each one prevails.
        std::vector<lto::SymbolResolution> resolutions;
        resolutions.reserve((*input)->symbols().size());
        for (const lto::InputFile::Symbol &symbol : (*input)->symbols()) {
            const bool is_default = symbol.getVisibility() == GlobalValue::DefaultVisibility;
            lto::SymbolResolution resolution;
            resolution.Prevailing = !symbol.isUndefined();
            // A symbol without an IR name comes from assembly, which LLVM cannot see into.
            resolution.VisibleToRegularObj = symbol.getIRName().empty() || symbol.isUsed() ||
                kept.contains(symbol.getIRName());
            resolution.ExportDynamic = is_dyn_lib && is_default && resolution.VisibleToRegularObj;
            resolution.FinalDefinitionInLinkageUnit = resolution.Prevailing && (!is_dyn_lib || !is_default);
            resolutions.push_back(resolution);
        }
        if (Error err = thin_link.add(std::move(*input), resolutions)) {
            *error_message = strdup(toString(std::move(err)).c_str());
            return true;
        }
    }

    // Called by the backends, each on its own thread, once per module. A slot of `written` belongs to
    // one module.
    std::vector<char> written(n, 0);
    auto add_stream = [&](unsigned task, const Twine &module_name) -> Expected<std::unique_ptr<CachedFileStream>> {
        // The module name is the path the module was read from. Should that ever not be so, the task
        // number still gives every module a file of its own, and the same one on every run: the
        // modules are all inputs of the same link, so which file holds which does not matter.
        const std::string name = module_name.str();
        const auto found = part_of_module.find(name);
        const size_t part = found != part_of_module.end() ? found->second : task % n;
        std::error_code ec;
        auto os = std::make_unique<raw_fd_ostream>(out_paths[part], ec, sys::fs::OF_None);
        if (ec) return errorCodeToError(ec);
        written[part] = 1;
        return std::make_unique<CachedFileStream>(std::move(os), out_paths[part]);
    };
    if (Error err = thin_link.run(add_stream)) note_error(toString(std::move(err)));

    for (size_t i = 0; i < n && first_error.empty(); i += 1) {
        if (!written[i]) first_error = std::string("the thin link wrote no object for ") + in_paths[i];
    }
    if (!first_error.empty()) {
        *error_message = strdup(first_error.c_str());
        return true;
    }
    return false;
}

void ZigLLVMParseCommandLineOptions(size_t argc, const char *const *argv) {
    cl::ParseCommandLineOptions(argc, argv);
}

bool ZigLLVMWriteArchive(const char *archive_name, const char **file_names, size_t file_name_count,
    ZigLLVMArchiveKind archive_kind, size_t *err_file_index_out, char **err_msg_out)
{
    SmallVector<NewArchiveMember, 4> new_members;
    for (size_t i = 0; i < file_name_count; i += 1) {
        Expected<NewArchiveMember> new_member = NewArchiveMember::getFile(file_names[i], true);
        Error err = new_member.takeError();
        if (err) {
            *err_file_index_out = i;
            const std::string msg = toString(std::move(err));
            *err_msg_out = (char *)malloc(msg.length() + 1);
            strcpy(*err_msg_out, msg.c_str());
            return true;
        }
        new_members.push_back(std::move(*new_member));
    }
    Error err = writeArchive(archive_name, new_members,
        SymtabWritingMode::NormalSymtab, static_cast<object::Archive::Kind>(archive_kind), true, false, nullptr);

    if (err) {
        *err_file_index_out = file_name_count;
        const std::string msg = toString(std::move(err));
        *err_msg_out = (char *)malloc(msg.length() + 1);
        strcpy(*err_msg_out, msg.c_str());
        return true;
    }

    return false;
}

// The header file in LLD 16 exposed these functions. As of 17 they are only
// exposed via a macro ("LLD_HAS_DRIVER") which I have copied and pasted the
// body of here so that you don't have to wonder what it is doing.
namespace lld {
    namespace coff {
        bool link(llvm::ArrayRef<const char *> args, llvm::raw_ostream &stdoutOS,
                llvm::raw_ostream &stderrOS, bool exitEarly, bool disableOutput);
    }
    namespace elf {
        bool link(llvm::ArrayRef<const char *> args, llvm::raw_ostream &stdoutOS,
                llvm::raw_ostream &stderrOS, bool exitEarly, bool disableOutput);
    }
    namespace wasm {
        bool link(llvm::ArrayRef<const char *> args, llvm::raw_ostream &stdoutOS,
                llvm::raw_ostream &stderrOS, bool exitEarly, bool disableOutput);
    }
}

bool ZigLLDLinkCOFF(int argc, const char **argv, bool can_exit_early, bool disable_output) {
    std::vector<const char *> args(argv, argv + argc);
    return lld::coff::link(args, llvm::outs(), llvm::errs(), can_exit_early, disable_output);
}

bool ZigLLDLinkELF(int argc, const char **argv, bool can_exit_early, bool disable_output) {
    std::vector<const char *> args(argv, argv + argc);
    return lld::elf::link(args, llvm::outs(), llvm::errs(), can_exit_early, disable_output);
}

bool ZigLLDLinkWasm(int argc, const char **argv, bool can_exit_early, bool disable_output) {
    std::vector<const char *> args(argv, argv + argc);
    return lld::wasm::link(args, llvm::outs(), llvm::errs(), can_exit_early, disable_output);
}

static_assert((FloatABI::ABIType)ZigLLVMFloatABI_Default == FloatABI::ABIType::Default, "");
static_assert((FloatABI::ABIType)ZigLLVMFloatABI_Soft == FloatABI::ABIType::Soft, "");
static_assert((FloatABI::ABIType)ZigLLVMFloatABI_Hard == FloatABI::ABIType::Hard, "");

static_assert((object::Archive::Kind)ZigLLVMArchiveKind_GNU == object::Archive::Kind::K_GNU, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_GNU64 == object::Archive::Kind::K_GNU64, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_BSD == object::Archive::Kind::K_BSD, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_DARWIN == object::Archive::Kind::K_DARWIN, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_DARWIN64 == object::Archive::Kind::K_DARWIN64, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_COFF == object::Archive::Kind::K_COFF, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_AIXBIG == object::Archive::Kind::K_AIXBIG, "");
