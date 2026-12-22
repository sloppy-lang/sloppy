// The kit's clang, when kit/build.sh links LLVM into llvm.so statically (KIT_LLVM) from one that has clang's libraries: C alone, in llvm.so beside
// the LLVM it shares with the writer and lld. `clang/bin/clang` (clang-main.c) is a small program that calls this, and a build starts it to
// prepare a package's own C, so a machine needs no clang of its own for that. It takes clang's command line, since the preparation asks clang's
// driver as well as its compiler: which directories an `#include` looks in, what it links with, and its AST. The headers that are clang's own
// (stddef.h and the rest) are in clang/lib/clang/VERSION/include, where clang looks for them from where it is.
#include <clang/Basic/DiagnosticIDs.h>
#include <clang/Basic/DiagnosticOptions.h>
#include <clang/CodeGen/CodeGenAction.h>
#include <clang/Driver/Compilation.h>
#include <clang/Driver/Driver.h>
#include <clang/Frontend/CompilerInstance.h>
#include <clang/Frontend/CompilerInvocation.h>
#include <clang/Frontend/FrontendActions.h>
#include <clang/Frontend/TextDiagnosticBuffer.h>
#include <clang/Frontend/TextDiagnosticPrinter.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/InitLLVM.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/TargetParser/Host.h>

using namespace clang;

// One compilation, as clang's driver asks it of `clang -cc1`: what a preparation asks for, and nothing else clang can do.
static int cc1(llvm::ArrayRef<const char *> args) {
    LLVMInitializeX86TargetInfo(); LLVMInitializeX86Target(); LLVMInitializeX86TargetMC(); LLVMInitializeX86AsmPrinter(); LLVMInitializeX86AsmParser();
    LLVMInitializeAArch64TargetInfo(); LLVMInitializeAArch64Target(); LLVMInitializeAArch64TargetMC(); LLVMInitializeAArch64AsmPrinter();
    LLVMInitializeAArch64AsmParser();
    auto invocation = std::make_shared<CompilerInvocation>();
    DiagnosticOptions options;
    TextDiagnosticBuffer early;
    DiagnosticsEngine diagnostics(DiagnosticIDs::create(), options, &early, false);
    bool right = CompilerInvocation::CreateFromArgs(*invocation, args, diagnostics);
    CompilerInstance compiler(invocation);
    compiler.createVirtualFileSystem();
    compiler.createDiagnostics();
    early.FlushDiagnostics(compiler.getDiagnostics());
    if (!right) return 1;
    std::unique_ptr<FrontendAction> action;
    switch (compiler.getFrontendOpts().ProgramAction) {
    case frontend::EmitObj: action = std::make_unique<EmitObjAction>(); break;
    case frontend::EmitAssembly: action = std::make_unique<EmitAssemblyAction>(); break;
    case frontend::EmitLLVM: action = std::make_unique<EmitLLVMAction>(); break;
    case frontend::EmitBC: action = std::make_unique<EmitBCAction>(); break;
    case frontend::ASTDump: action = std::make_unique<ASTDumpAction>(); break;
    case frontend::PrintPreprocessedInput: action = std::make_unique<PrintPreprocessedAction>(); break;
    case frontend::RunPreprocessorOnly: action = std::make_unique<PreprocessOnlyAction>(); break;
    case frontend::ParseSyntaxOnly: action = std::make_unique<SyntaxOnlyAction>(); break;
    default:
        llvm::errs() << "clang: the kit's clang compiles C, and doesn't do this\n";
        return 1;
    }
    return compiler.ExecuteAction(*action) ? 0 : 1;
}

extern "C" __attribute__((visibility("default"))) int sloppy_kit_clang(int argc, const char **argv) {
    llvm::InitLLVM init(argc, argv);
    llvm::SmallVector<const char *, 64> args(argv, argv + argc);
    // The driver starts itself for each compilation where one command has several.
    if (args.size() > 1 && llvm::StringRef(args[1]) == "-cc1") return cc1(llvm::ArrayRef<const char *>(args).drop_front(2));
    static int here;
    std::string self = llvm::sys::fs::getMainExecutable(argv[0], &here);
    DiagnosticOptions options;
    TextDiagnosticPrinter printer(llvm::errs(), options);
    printer.setPrefix("clang");
    DiagnosticsEngine diagnostics(DiagnosticIDs::create(), options, &printer, false);
    driver::Driver driver(self, llvm::sys::getDefaultTargetTriple(), diagnostics);
    // The driver keeps a reference to it, so it has to outlive the compilation.
    auto run = [](llvm::SmallVectorImpl<const char *> &words) { return cc1(llvm::ArrayRef<const char *>(words).drop_front(2)); };
    driver.CC1Main = run;
    std::unique_ptr<driver::Compilation> compilation(driver.BuildCompilation(args));
    if (!compilation || compilation->containsError()) return 1;
    llvm::SmallVector<std::pair<int, const driver::Command *>, 4> failed;
    int code = driver.ExecuteCompilation(*compilation, failed);
    for (auto &command : failed) if (command.first && !code) code = command.first;
    return code < 0 || code > 125 ? 1 : code;
}
