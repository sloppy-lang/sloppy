// The kit's linker, when kit/build.sh links LLVM into llvm.so statically (KIT_LLVM): lld's ELF driver, in llvm.so beside the LLVM it shares
// with the writer, so the kit carries LLVM once. `ld.lld` (lld-main.c) is a small program that calls this, and a build starts it as a child
// for each link, as it starts the system's ld.lld with a kit built without KIT_LLVM. lld names its flavor by the name it was started as.
// Mach-O and WebAssembly are a driver each more here, and their libraries in build.sh, when a target needs them.
#include <lld/Common/Driver.h>
#include <llvm/Plugins/PassPlugin.h>
#include <llvm/Support/InitLLVM.h>
#include <llvm/Support/raw_ostream.h>

LLD_HAS_DRIVER(elf)

extern "C" __attribute__((visibility("default"))) int sloppy_kit_lld(int argc, const char **argv) {
    llvm::InitLLVM init(argc, argv);
    lld::Result result = lld::lldMain(llvm::ArrayRef<const char *>(argv, argc), llvm::outs(), llvm::errs(), {{lld::Gnu, &lld::elf::link}});
    return result.retCode;
}

// LLVM's release lists Polly among its static extensions, which LTO registers; a build never runs LTO, so this stands in for it, and the kit
// links neither Polly nor its ISL (kit/build.sh), as it links no target but x86-64's and AArch64's.
llvm::PassPluginLibraryInfo getPollyPluginInfo() {
    return {LLVM_PLUGIN_API_VERSION, "Polly", "none", [](llvm::PassBuilder &) {}};
}
