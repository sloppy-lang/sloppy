// clang++ -O3 -DNDEBUG -fPIC -shared llvm.cpp $(llvm-config --cxxflags --ldflags --libs --system-libs) -o llvm.so
#include "lab.h"

#include <llvm-c/Core.h>
#include <llvm/ADT/SetVector.h>
#include <llvm/ADT/StringMap.h>
#include <llvm/ADT/StringSet.h>
#include <llvm/Bitcode/BitcodeReader.h>
#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/Analysis/CFG.h>
#include <llvm/IR/DIBuilder.h>
#include <llvm/IR/DebugInfoMetadata.h>
#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/LLVMRemarkStreamer.h>
#include <llvm/IR/InstIterator.h>
#include <llvm/IR/Intrinsics.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/MDBuilder.h>
#include <llvm/IR/Module.h>
#include <llvm/IR/NoFolder.h>
#include <llvm/IR/PassTimingInfo.h>
#include <llvm/IR/Verifier.h>
#include <llvm/Linker/IRMover.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Object/Archive.h>
#include <llvm/Object/ELFObjectFile.h>
#include <llvm/Object/ObjectFile.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Remarks/RemarkStreamer.h>
#include <llvm/Config/llvm-config.h>
#include <llvm/Support/BLAKE3.h>
#include <llvm/Support/CommandLine.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/ToolOutputFile.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/Support/thread.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/Transforms/IPO/AlwaysInliner.h>
#include <llvm/Transforms/Instrumentation/AddressSanitizer.h>
#include <llvm/Transforms/Instrumentation/ThreadSanitizer.h>

#include <algorithm>
#include <map>
#include <array>
#include <atomic>
#include <chrono>
#include <fcntl.h>
#include <cstring>
#include <dlfcn.h>
#include <elf.h>
#include <link.h>
#include <sched.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <mutex>
#include <optional>
#include <vector>

using namespace llvm;

// Builds with LLVM 20 too, which Alpine 3.22 has (the Dockerfile): until 21, a module and the target registry took a triple as text.
#if LLVM_VERSION_MAJOR >= 21
#define TRIPLE_ARG(triple) (triple)
#else
#define TRIPLE_ARG(triple) ((triple).str())
#endif

// What it writes for when it's told nothing: the machine it was built for. The runtime is made for the same (src/backend_kit_make.odin).
#if defined(__aarch64__) && defined(__GLIBC__)
#define HOST_TRIPLE "aarch64-unknown-linux-gnu"
#elif defined(__aarch64__)
#define HOST_TRIPLE "aarch64-unknown-linux-musl"
#elif defined(__GLIBC__)
#define HOST_TRIPLE "x86_64-pc-linux-gnu"
#else
#define HOST_TRIPLE "x86_64-unknown-linux-musl"
#endif

namespace {

// What this writer writes for, as the compiler last said through lab_target: a target's triple, as `--target` names it, or empty for this
// machine's. Emits on several threads read it, and the compiler says it each time it loads the writer.
std::mutex target_lock;
std::string target_name;

std::string current_target() {
    std::lock_guard<std::mutex> hold(target_lock);
    return target_name;
}

// A target machine for each emit, so emits on several threads don't wait
// for each other. Making one takes well under a millisecond. x86-64 as
// clang's `x86-64`, and AArch64 as clang's for Linux, `generic` with NEON.
struct X86 {
    Triple triple{HOST_TRIPLE};
    std::string error;
    std::unique_ptr<TargetMachine> machine;

    explicit X86(CodeGenOptLevel level, bool sections = false, const std::string &name = current_target()) {
        static std::once_flag once;
        std::call_once(once, [] {
            LLVMInitializeX86TargetInfo();
            LLVMInitializeX86Target();
            LLVMInitializeX86TargetMC();
            LLVMInitializeX86AsmPrinter();
            LLVMInitializeX86AsmParser();
            LLVMInitializeAArch64TargetInfo();
            LLVMInitializeAArch64Target();
            LLVMInitializeAArch64TargetMC();
            LLVMInitializeAArch64AsmPrinter();
            LLVMInitializeAArch64AsmParser();
        });
        if (!name.empty())
            triple = Triple(Triple::normalize(name));
        const bool arm = triple.getArch() == Triple::aarch64;
        if (!arm && triple.getArch() != Triple::x86_64) {
            error = "no target " + name;
            return;
        }
        const Target *target = TargetRegistry::lookupTarget(TRIPLE_ARG(triple), error);
        if (!target)
            return;
        TargetOptions options;
        options.FunctionSections = options.DataSections = sections;
        // As clang has it on Linux: a constructor, such as the runtime's that reports a fatal signal, goes in .init_array, which glibc runs;
        // LLVM's default is .ctors, which it doesn't.
        options.UseInitArray = true;
        machine.reset(target->createTargetMachine(TRIPLE_ARG(triple), arm ? "generic" : "x86-64", arm ? "+v8a,+fp-armv8,+neon" : "", options,
            Reloc::PIC_, std::nullopt, level));
        if (!machine)
            error = "cannot create a target machine for " + triple.str();
    }
};

// LAB_LLVM_TIME=1 reports where each emit's time went, on stderr.
static bool timing() {
    static bool on = std::getenv("LAB_LLVM_TIME") != nullptr;
    return on;
}
static double since(std::chrono::steady_clock::time_point &at) {
    auto now = std::chrono::steady_clock::now();
    double ms = std::chrono::duration<double, std::milli>(now - at).count();
    at = now;
    return ms;
}

// LAB_LLVM_ARGS="-fast-isel=false ..." passes LLVM's own options, once per
// load of this writer. Counts are reset first, as LLVM may outlive a load.
static void llvm_args() {
    static std::once_flag once;
    std::call_once(once, [] {
        const char *text = std::getenv("LAB_LLVM_ARGS");
        if (!text || !*text)
            return;
        static std::vector<std::string> words;
        std::string word;
        for (const char *c = text;; ++c) {
            if (*c == ' ' || *c == 0) {
                if (!word.empty())
                    words.push_back(word), word.clear();
                if (*c == 0)
                    break;
            } else {
                word += *c;
            }
        }
        std::vector<const char *> argv{"lab-llvm"};
        for (auto &w : words)
            argv.push_back(w.c_str());
        cl::ResetAllOptionOccurrences();
        cl::ParseCommandLineOptions(int(argv.size()), argv.data(), "", &errs());
    });
}

// LAB_LLVM_VERIFY=0 leaves out LLVM's verifier: lab IR was verified already.
static bool llvm_verify() {
    const char *text = std::getenv("LAB_LLVM_VERIFY");
    return !text || std::atoi(text) != 0;
}

// A signature's parameters as LLVM's. A run of LAB_STACK words is one argument,
// which a byval pointer puts in memory as it is.
struct Params {
    SmallVector<Type *, 8> types;
    struct Place { unsigned arg, word; };
    SmallVector<Place, 8> at; // for each of the signature's
    SmallVector<std::pair<unsigned, ArrayType *>, 2> runs;

    template<class F> Params(const LabSig &sig, LLVMContext &context, F type) {
        auto *word = Type::getInt64Ty(context);
        for (unsigned i = 0; i < sig.count; ++i) {
            if (sig.params[i] != LAB_STACK) {
                at.push_back({unsigned(types.size()), 0});
                types.push_back(type(sig.params[i]));
                continue;
            }
            if (i && sig.params[i - 1] == LAB_STACK) {
                at.push_back({at.back().arg, at.back().word + 1});
                runs.back().second = ArrayType::get(word, at.back().word + 1);
                continue;
            }
            at.push_back({unsigned(types.size()), 0});
            runs.push_back({unsigned(types.size()), ArrayType::get(word, 1)});
            types.push_back(PointerType::get(context, 0));
        }
    }

    // What a function's declaration, or a call of one, says of each value. Whoever makes a bool extends it to 32 bits, as a call can have a
    // function's bool for a word (see `defined`). On x86-64 the other side counts on that, as C does there. On AArch64 C leaves what's above the
    // low byte open, so nothing's said of a bool from the other side: a function's own parameters, or what a call gives. What a function gives
    // itself, `body` says.
    template<class T> void attributes(T *site, const LabSig &sig, bool arm64) const {
        const bool call = std::is_same_v<T, CallInst>;
        if (sig.result == LAB_BOOL && !arm64)
            site->addRetAttr(Attribute::ZExt);
        for (unsigned i = 0; i < sig.count; ++i)
            if (sig.params[i] == LAB_BOOL && (call || !arm64))
                site->addParamAttr(at[i].arg, Attribute::ZExt);
            else if (sig.params[i] == LAB_SRET) // which AArch64 passes in x8
                site->addParamAttr(at[i].arg, Attribute::getWithStructRetType(site->getContext(), Type::getInt8Ty(site->getContext())));
        for (auto [arg, array] : runs) {
            site->addParamAttr(arg, Attribute::getWithByValType(site->getContext(), array));
            site->addParamAttr(arg, Attribute::getWithAlignment(site->getContext(), Align(8)));
        }
    }
};

// Debug information for a module whose functions have lines (lab ABI 9), as clang -g writes it for C: a compile
// unit, a subprogram for each function, a line for each instruction, and unwind tables and frame pointers, so a
// debugger and a backtrace can walk the stack. Only `Writer::body` calls it, through `begin` and `at`.
struct DebugLines {
    DIBuilder builder;
    const LabModule &input;
    DICompileUnit *unit = nullptr;
    StringMap<DIFile *> files;
    DISubroutineType *type = nullptr;
    DIType *shown[LAB_SHOWN_FLOAT32 + 1] = {};
    std::vector<DIType *> types; // the module's (lab ABI 10), as they're asked for
    DIType *void_type = nullptr;

    DebugLines(Module &module, const LabModule &input) : builder(module), input(input), types(input.types ? input.type_count : 0) {}

    // A word as a debugger is to show it when it has no type. A bool is the whole word, as a slot holds it, and a float its bits.
    DIType *type_of(uint8_t kind) {
        if (kind > LAB_SHOWN_FLOAT32 || kind == LAB_SHOWN_NONE)
            kind = LAB_SHOWN_OBJECT;
        DIType *&t = shown[kind];
        if (!t) {
            switch (kind) {
            case LAB_SHOWN_INT: t = builder.createBasicType("int", 64, dwarf::DW_ATE_signed); break;
            case LAB_SHOWN_BOOL: t = builder.createBasicType("bool", 64, dwarf::DW_ATE_boolean); break;
            case LAB_SHOWN_FLOAT: t = builder.createBasicType("float", 64, dwarf::DW_ATE_float); break;
            case LAB_SHOWN_UNSIGNED: t = builder.createBasicType("unsigned", 64, dwarf::DW_ATE_unsigned); break;
            case LAB_SHOWN_FLOAT32: t = builder.createBasicType("f32", 32, dwarf::DW_ATE_float); break; // the word's low half
            case LAB_SHOWN_STRING:
                t = builder.createPointerType(builder.createForwardDecl(dwarf::DW_TAG_structure_type, "string", unit, nullptr, 0), 64, 0, std::nullopt, "string");
                break;
            default:
                t = builder.createPointerType(builder.createForwardDecl(dwarf::DW_TAG_structure_type, "object", unit, nullptr, 0), 64, 0, std::nullopt, "object");
            }
        }
        return t;
    }

    static unsigned encoding(uint8_t shown) {
        switch (shown) {
        case LAB_SHOWN_INT: return dwarf::DW_ATE_signed;
        case LAB_SHOWN_BOOL: return dwarf::DW_ATE_boolean;
        case LAB_SHOWN_FLOAT:
        case LAB_SHOWN_FLOAT32: return dwarf::DW_ATE_float;
        default: return dwarf::DW_ATE_unsigned;
        }
    }

    uint64_t size_of(uint32_t at) const { return at && at <= input.type_count ? uint64_t(input.types[at - 1].size) * 8 : 0; }

    // Type `at` of the module's table, 1 + its index, as DWARF: a struct is put in the table as a temporary before its members, so one
    // that reaches itself through a pointer refers to it, and replaced once they're made.
    DIType *table_type(uint32_t at) {
        if (!at || at > types.size())
            return nullptr;
        if (types[at - 1])
            return types[at - 1];
        const LabType &t = input.types[at - 1];
        StringRef name = t.name ? StringRef(t.name) : StringRef();
        DIFile *where = unit ? unit->getFile() : nullptr;
        switch (t.kind) {
        case LAB_TYPE_BASE:
            return types[at - 1] = builder.createBasicType(name, uint64_t(t.size) * 8, encoding(t.shown));
        case LAB_TYPE_POINTER: {
            if (!t.of) {
                if (!void_type)
                    void_type = builder.createPointerType(nullptr, 64);
                return types[at - 1] = void_type;
            }
            // What it points at is in the table before its members are, so a struct that points back at itself ends here.
            DIType *of = table_type(t.of);
            return types[at - 1] = builder.createPointerType(of, 64);
        }
        case LAB_TYPE_TYPEDEF: {
            DIType *of = table_type(t.of);
            return types[at - 1] = builder.createTypedef(of, name, where, 0, unit);
        }
        case LAB_TYPE_STRUCT:
        case LAB_TYPE_UNION: {
            bool is_union = t.kind == LAB_TYPE_UNION;
            auto *temp = builder.createReplaceableCompositeType(is_union ? dwarf::DW_TAG_union_type : dwarf::DW_TAG_structure_type, name, unit, where, 0, 0,
                                                                uint64_t(t.size) * 8, 64);
            types[at - 1] = temp;
            SmallVector<Metadata *, 16> members;
            for (uint32_t k = 0; k < t.member_count; ++k) {
                const LabMember &m = t.members[k];
                DIType *of = table_type(m.type);
                if (!of)
                    continue;
                members.push_back(builder.createMemberType(temp, m.name ? m.name : "", where, 0, size_of(m.type) ? size_of(m.type) : 64, 0,
                                                           uint64_t(m.offset) * 8, DINode::FlagZero, of));
            }
            auto elements = builder.getOrCreateArray(members);
            DICompositeType *made = is_union ? builder.createUnionType(unit, name, where, 0, uint64_t(t.size) * 8, 0, DINode::FlagZero, elements)
                                             : builder.createStructType(unit, name, where, 0, uint64_t(t.size) * 8, 0, DINode::FlagZero, nullptr, elements);
            types[at - 1] = made;
            builder.replaceTemporary(TempDIType(temp), made);
            return made;
        }
        }
        return nullptr;
    }

    // Each named parameter and local of `f`, declared where its word is: a SLOT is one already, and any other value gets
    // a word of its own in the frame, which `stores` says to write when the value is made. As clang -O0 does, so a local
    // can be read anywhere in the function, and holds 0 until it's made. One of more than a word is declared a piece at a time.
    void locals(IRBuilder<NoFolder> &ir, DISubprogram *sp, const LabFn &f, std::vector<Value *> &values, std::vector<Value *> &stores,
                std::vector<SmallVector<AllocaInst *, 1>> &clears, const std::map<std::pair<uint16_t, uint16_t>, DILexicalBlock *> &made) {
        if (!sp || !f.names)
            return;
        auto &entry = ir.GetInsertBlock()->getParent()->getEntryBlock();
        std::vector<bool> args(LAB_MAX_PARAMS + 1);
        auto word_of = [&](uint16_t value) -> AllocaInst * {
            if (value >= f.count)
                return nullptr;
            Value *storage = f.code[value].op == OP_SLOT ? values[value] : stores[value];
            if (!storage) {
                IRBuilder<NoFolder> first(&entry, entry.begin());
                auto *word = first.CreateAlloca(ir.getInt64Ty());
                word->setAlignment(Align(8));
                first.CreateStore(ir.getInt64(0), word);
                stores[value] = storage = word;
            }
            return dyn_cast<AllocaInst>(storage);
        };
        // Which are parameters, the first name of each argument, in order.
        std::vector<unsigned> arg_of(f.name_count);
        for (size_t k = 0; k < f.name_count; ++k) {
            const LabName &n = f.names[k];
            if (n.value >= f.count || !n.name)
                continue;
            const LabInst &def = f.code[n.value];
            unsigned arg = def.op == OP_ARG ? def.a + 1u : def.op == OP_SLOT && def.a < f.count && f.code[def.a].op == OP_ARG ? f.code[def.a].a + 1u : 0;
            if (arg > LAB_MAX_PARAMS || (arg && args[arg]) || n.local)
                arg = 0;
            args[arg] = true;
            arg_of[k] = arg;
        }
        // Declared last first: LLVM writes a scope's variables in the reverse of the order they're made, and a debugger lists them as
        // they're written, so `info locals` has them in the source's order.
        for (size_t k = f.name_count; k-- > 0;) {
            const LabName &n = f.names[k];
            if (n.value >= f.count || !n.name)
                continue;
            const unsigned arg = arg_of[k];
            DIType *of = n.type ? table_type(n.type) : nullptr;
            if (!of)
                of = type_of(n.shown);
            DIScope *in = sp;
            if (!arg && n.scope_last)
                if (auto found = made.find({n.scope_head, n.scope_last}); found != made.end())
                    in = found->second;
            DILocalVariable *var = arg ? builder.createParameterVariable(sp, n.name, arg, sp->getFile(), n.line, of, true)
                                       : builder.createAutoVariable(in, n.name, sp->getFile(), n.line, of, true);
            auto *location = DILocation::get(sp->getContext(), n.line, 0, in);
            // A name of several words whose type is missing, or smaller than they are, is its first word alone, as a fragment can't be
            // outside its variable.
            uint32_t words = 1 + (n.more ? n.more_count : 0);
            if (words > 1 && of->getSizeInBits() < 64ull * words)
                words = 1;
            for (uint32_t w = 0; w < words; ++w) {
                AllocaInst *alloca = word_of(w == 0 ? n.value : n.more[w - 1]);
                if (!alloca)
                    continue;
                DIExpression *expression = words == 1 ? builder.createExpression()
                                                      : DIExpression::createFragmentExpression(builder.createExpression(), 64 * w, 64).value_or(nullptr);
                if (!expression)
                    continue;
                builder.insertDeclare(alloca, var, expression, location, InsertPosition(std::next(alloca->getIterator())));
                // Only a word of the debugger's own: a SLOT is the program's.
                const uint16_t held = w == 0 ? n.value : n.more[w - 1];
                for (uint16_t k = 0; n.gone && k < n.gone_count && f.code[held].op != OP_SLOT; ++k)
                    if (n.gone[k] < f.count)
                        clears[n.gone[k]].push_back(alloca);
            }
        }
    }

    // Whether any function the writer is given has lines, and so whether there's anything to write.
    static bool wanted(const LabModule &input, ArrayRef<uint32_t> own) {
        for (uint32_t i : own)
            if (input.functions[i].file && (input.functions[i].lines || input.functions[i].name))
                return true;
        return false;
    }

    DIFile *file(StringRef path) {
        DIFile *&f = files[path];
        if (!f) {
            SmallString<256> dir;
            sys::fs::current_path(dir);
            f = builder.createFile(path, path.starts_with("/") ? StringRef() : StringRef(dir));
        }
        return f;
    }

    static uint32_t first_line(const LabFn &f) {
        for (size_t i = 0; f.lines && i < f.count; ++i)
            if (f.lines[i])
                return f.lines[i];
        return 0;
    }

    // The subprogram of `fn`, made from lab function `f`, or null if it has no lines. From ABI 10, one with a name and a file but no
    // lines has one too, at line 0, so a debugger, a sanitizer and addr2line call its frames by that name, and code inlined into it keeps
    // its own.
    DISubprogram *begin(Function *fn, const LabFn &f) {
        if (!f.file || !f.lines && !f.name)
            return nullptr;
        DIFile *where = file(f.file);
        if (!unit) {
            // The unit is named for the first file with lines, where there is one, and not for the entry's.
            DIFile *named = where;
            for (size_t i = 0; !f.lines && i < input.count; ++i)
                if (input.functions[i].lines && input.functions[i].file) {
                    named = file(input.functions[i].file);
                    break;
                }
            // No name index: lld joins each object's, and gdb ignores what it then finds, as clang without -gpubnames.
            unit = builder.createCompileUnit(dwarf::DW_LANG_C99, named, "sloppy", false, "", 0, "", DICompileUnit::FullDebug, 0, true,
                                             false, DICompileUnit::DebugNameTableKind::None);
            type = builder.createSubroutineType(builder.getOrCreateTypeArray({}));
            Module &m = *fn->getParent();
            m.addModuleFlag(Module::Warning, "Dwarf Version", 5);
            m.addModuleFlag(Module::Warning, "Debug Info Version", DEBUG_METADATA_VERSION);
        }
        const uint32_t line = first_line(f);
        // No linkage name: gdb shows that, for C, over the name, and the symbol says it anyway.
        auto *sp = builder.createFunction(where, f.name ? StringRef(f.name) : fn->getName(), StringRef(), where, line, type, line,
                                          DINode::FlagPrototyped, DISubprogram::SPFlagDefinition);
        fn->setSubprogram(sp);
        fn->setUWTableKind(UWTableKind::Async);
        fn->addFnAttr("frame-pointer", "all");
        return sp;
    }

    // Where the instructions that follow are from: the line, or the one before when it's 0.
    static void at(IRBuilder<NoFolder> &ir, DIScope *sp, uint32_t line) {
        if (sp && line)
            ir.SetCurrentDebugLocation(DILocation::get(sp->getContext(), line, 0, sp));
    }

    // The scope of each instruction: the innermost loop a name is seen in only there (from ABI 10, LabName.scope_last) that holds it, as
    // a lexical block, else the function. A name of a loop is then not among a debugger's locals after it, as a C block's isn't.
    std::vector<DIScope *> blocks(DISubprogram *sp, const LabFn &f, std::map<std::pair<uint16_t, uint16_t>, DILexicalBlock *> &made) {
        std::vector<DIScope *> scope(f.count, sp);
        std::vector<std::pair<uint16_t, uint16_t>> ranges;
        for (size_t k = 0; f.names && k < f.name_count; ++k) {
            const LabName &n = f.names[k];
            if (n.scope_last && n.scope_head <= n.scope_last && n.scope_last < f.count)
                ranges.push_back({n.scope_head, n.scope_last});
        }
        // Outer first, so each block's parent is made before it and an inner one is written over an outer one.
        std::sort(ranges.begin(), ranges.end(), [](auto a, auto b) { return a.second - a.first != b.second - b.first ? a.second - a.first > b.second - b.first : a < b; });
        for (auto r : ranges) {
            if (made.count(r))
                continue;
            uint32_t line = 0;
            for (size_t i = r.first; i <= r.second && !line; ++i)
                line = f.lines[i];
            auto *block = builder.createLexicalBlock(scope[r.first], sp->getFile(), line ? line : first_line(f), 0);
            made[r] = block;
            for (size_t i = r.first; i <= r.second; ++i)
                scope[i] = block;
        }
        return scope;
    }

    void finish() {
        if (unit)
            builder.finalize();
    }
};

// How many bytes a narrow operation (ABI 12) is made in, or 0 for the word.
static unsigned narrow(const LabInst &ins) {
    switch (ins.op) {
    case OP_OFFSET: if (ins.kind != LAB_I64) return 0; break;
    case OP_WMUL: case OP_AND: case OP_OR: case OP_XOR: case OP_SHL: case OP_SHR: case OP_SAR: case OP_DIV: case OP_REM: break;
    case OP_ADD: case OP_SUB: case OP_MUL: return ins.few[0] == 4 ? 4 : 0;
    default: return 0;
    }
    return ins.few[0] == 1 || ins.few[0] == 2 || ins.few[0] == 4 ? ins.few[0] : 0;
}

// The names in LabRelease::narrow, or null where our own optimizer hasn't gone over the module.
static std::unique_ptr<StringSet<>> narrow_before(const LabRelease *release) {
    if (!release || !release->optimized)
        return nullptr;
    auto names = std::make_unique<StringSet<>>();
    for (size_t i = 0; i < release->narrow_count; ++i)
        names->insert(release->narrow[i]);
    return names;
}

// Whether nobody else can have the address of something in a function's frame: it's only loaded from and stored to there, or some bytes further. An
// address that's passed, returned, compared, stored or made a number may be anywhere after that.
static bool stays_here(const Value *address) {
    return all_of(address->users(), [&](const User *user) {
        if (const auto *store = dyn_cast<StoreInst>(user))
            return store->getValueOperand() != address;
        return isa<LoadInst>(user) || (isa<GetElementPtrInst>(user) && stays_here(user));
    });
}

// Marks the calls in a function `tail`. One that's the last thing the function does is then a jump in the machine code, and what's called goes back
// to whoever called this function. So one that lets go of an object ends in a jump to what frees it.
//
// `tail` promises that what's called touches nothing in this function's frame, which is gone by then, and nobody checks that. So a function gets no
// marks at all if somebody else could have an address in its frame. What's in the frame when LLVM is given the function is an alloca, or a
// parameter that comes as words on the stack, and this looks at what's done with every one of them, whatever it's there for:
//
// - A SLOT, which only LOAD and STORE can say anything of.
// - The word where a debugger finds what a variable has, which is only written.
// - A ROOM. That can be passed on, by its address or by one that's further on, be stored, or be one of two addresses.
// - What a call takes on the stack, and the ROOM for a result that's returned through memory. The call is always given their addresses.
// - A parameter that came on the stack. ARG only loads from it.
//
// What the machine code adds to the frame, as a register's value over a call, has an address that nothing in the function knows.
static void mark_tails(Function &fn) {
    if (!all_of(fn.args(), [](const Argument &arg) { return !arg.hasByValAttr() || stays_here(&arg); }))
        return;
    SmallVector<CallInst *, 32> calls;
    for (Instruction &ins : instructions(fn)) {
        if (isa<AllocaInst>(ins) && !stays_here(&ins))
            return;
        if (auto *call = dyn_cast<CallInst>(&ins); call && !isa<IntrinsicInst>(call))
            calls.push_back(call);
    }
    for (CallInst *call : calls)
        call->setTailCall();
}

struct Writer {
    LLVMContext context;
    Module module{"lab.ll", context};
    IRBuilder<NoFolder> ir{context};
    bool arm64 = false; // it's for AArch64, where C's bool is only its low byte: see Params::attributes
    // With lines, the debug information (see `DebugLines`).
    std::unique_ptr<DebugLines> lines;
    // Nothing a lab function calls unwinds: C code, or other lab functions.
    // Saying so leaves out unwind tables.
    bool nounwind = false;
    bool unwind = false; // but every function has one anyway: see Mode::unwind
    // An optimized build's OFFSET by a constant scale is a GEP over items of that size, as clang writes C's `items[i]`, not over bytes
    // by `i << 3`: LLVM's cost of a loop then counts the scaling as the address mode it becomes, and unrolls a sum of floats as far
    // as it does C's (8, not 4).
    bool scaled = false;
    // A release build makes what's narrow (ABI 12) in that many bits, as clang does C's. Elsewhere it makes the word's operation, as
    // the native writer does: a debug or sanitized part is then the one it was before ABI 12. Only a checked ADD, SUB or MUL of 32 bits
    // differs, and only release builds send it.
    bool narrowed = false;
    const StringSet<> *before = nullptr; // see `narrow_before`
    // Whether it's a release that our own optimizer went over. LLVM is then told what its own passes find in any other one, or the runtime says:
    // which calls can be a jump (`mark_tails`), and which way a branch on an object's flags usually goes (`say_usual`).
    bool ours = false;
    unsigned width(const LabInst &ins) const {
        const unsigned n = narrow(ins);
        return narrowed || ins.op == OP_ADD || ins.op == OP_SUB || ins.op == OP_MUL ? n : 0;
    }

    Type *type(uint8_t kind) {
        switch (kind) {
        case LAB_VOID: return ir.getVoidTy();
        case LAB_BOOL: return ir.getInt1Ty();
        case LAB_I64: return ir.getInt64Ty();
        case LAB_STR:
        case LAB_OBJ:
        case LAB_ADDR:
        case LAB_SRET: return ir.getPtrTy();
        case LAB_OPTIONAL: return StructType::get(ir.getInt64Ty(), ir.getInt64Ty());
        case LAB_F64: return ir.getDoubleTy();
        case LAB_PAIR_F64: return StructType::get(ir.getInt64Ty(), ir.getDoubleTy());
        case LAB_F64_I64: return StructType::get(ir.getDoubleTy(), ir.getInt64Ty());
        case LAB_F64_F64: return StructType::get(ir.getDoubleTy(), ir.getDoubleTy());
        default: llvm_unreachable("invalid verified signature");
        }
    }

    // The IR lets an address stand for a word and back; LLVM wants to be told.
    Value *as(Value *v, uint8_t kind) {
        if (kind == LAB_F64) return ir.CreateBitCast(as(v, LAB_I64), ir.getDoubleTy());
        if (v->getType()->isDoubleTy()) return ir.CreateBitCast(v, ir.getInt64Ty());
        if (kind == LAB_I64 && v->getType()->isIntegerTy(1)) return ir.CreateZExt(v, ir.getInt64Ty());
        if (kind == LAB_BOOL && !v->getType()->isIntegerTy(1)) return ir.CreateIsNotNull(v);
        if (kind == LAB_I64 && v->getType()->isPointerTy()) return ir.CreatePtrToInt(v, ir.getInt64Ty());
        if (type(kind)->isPointerTy() && v->getType()->isIntegerTy(64)) return ir.CreateIntToPtr(v, ir.getPtrTy());
        return v;
    }

    // A slot holds a word, or an address as one.
    Value *word(Value *v) { return v->getType()->isPointerTy() ? v : as(v, LAB_I64); }

    Value *real(Value *v, unsigned width) {
        v = as(v, LAB_I64);
        if (width == 4) return ir.CreateBitCast(ir.CreateTrunc(v, ir.getInt32Ty()), ir.getFloatTy());
        return ir.CreateBitCast(v, ir.getDoubleTy());
    }
    Value *bits(Value *v) {
        if (v->getType()->isFloatTy()) v = ir.CreateBitCast(v, ir.getInt32Ty());
        if (v->getType()->isIntegerTy()) return ir.CreateZExt(v, ir.getInt64Ty());
        return ir.CreateBitCast(v, ir.getInt64Ty());
    }

    Params params(const LabSig &sig) {
        return Params(sig, context, [&](uint8_t kind) { return type(kind); });
    }

    // Room in the frame, allocated once however often it's passed.
    Value *room(Type *type) {
        auto &entry = ir.GetInsertBlock()->getParent()->getEntryBlock();
        IRBuilder<NoFolder> first(&entry, entry.begin());
        auto *made = first.CreateAlloca(type);
        made->setAlignment(Align(8));
        return made;
    }

    // Which of a signature's parameters is LAB_SRET, or -1. LLVM has a function with one return nothing, so the result the IR says it
    // has, the address it was given, is that parameter's.
    static int sret(const LabSig &sig) {
        for (unsigned i = 0; i < sig.count; ++i)
            if (sig.params[i] == LAB_SRET)
                return int(i);
        return -1;
    }
    Type *result_type(const LabSig &sig) { return sret(sig) >= 0 ? ir.getVoidTy() : type(sig.result); }

    Function *declare(const LabSig &sig) {
        if (Function *fn = module.getFunction(sig.name))
            return fn;
        const Params to = params(sig);
        auto *ty = FunctionType::get(result_type(sig), to.types, false);
        auto *fn = Function::Create(ty, Function::ExternalLinkage, sig.name, module);
        to.attributes(fn, sig, arm64);
        if (nounwind)
            fn->setDoesNotThrow();
        return fn;
    }

    Value *literal(const char *symbol) {
        auto *global = module.getGlobalVariable(symbol);
        if (!global)
            global = new GlobalVariable(module, ir.getPtrTy(), true,
                GlobalValue::ExternalLinkage, nullptr, symbol);
        return ir.CreateLoad(ir.getPtrTy(), global);
    }

    Value *at(Value *base, int64_t offset) {
        return ir.CreateGEP(ir.getInt8Ty(), as(base, LAB_OBJ), ir.getInt64(offset));
    }
    // What an OFFSET and an AT make: a word or an address, and that many bytes further.
    Value *further(Value *base, Value *by, uint8_t kind) {
        if (kind == LAB_I64) return ir.CreateAdd(as(base, LAB_I64), by);
        // A zero base converts an address word back to a pointer.
        // GEP from null carries no allocation provenance: LLVM can
        // eliminate the entire non-null path on a subsequent load.
        if (isa<ConstantPointerNull>(base)) return ir.CreateIntToPtr(by, ir.getPtrTy());
        return ir.CreateGEP(ir.getInt8Ty(), base, by);
    }

    Value *call(const LabInst &ins, const std::vector<Value *> &values) {
        const LabSig &sig = *ins.callee;
        const Params to = params(sig);
        SmallVector<Value *, 6> args;
        for (unsigned i = 0; i < sig.count; ++i) {
            if (sig.params[i] == LAB_STACK) {
                if (to.at[i].word == 0)
                    for (auto [arg, array] : to.runs)
                        if (arg == to.at[i].arg) args.push_back(room(array));
                ir.CreateAlignedStore(as(values[ins.args[i]], LAB_I64), at(args.back(), 8 * to.at[i].word), Align(8));
                continue;
            }
            if (sig.params[i] == LAB_ADDR) {
                auto *data = ConstantDataArray::getString(context, ins.text[i]);
                args.push_back(new GlobalVariable(module, data->getType(), true,
                    GlobalValue::PrivateLinkage, data));
            } else {
                args.push_back(as(values[ins.args[i]], sig.params[i]));
            }
        }
        CallInst *result;
        // A variadic function's type names the parameters before its `...`, and LLVM passes the rest as C passes them, with how many
        // float registers they use in %al.
        const bool variadic = ins.value && (ins.op == OP_CALL || ins.op == OP_CALL_PTR);
        FunctionType *callee = FunctionType::get(result_type(sig), to.types, false);
        if (variadic) {
            const unsigned named = unsigned(std::clamp<int64_t>(ins.value - 1, 0, sig.count)); // the compiler checked it
            callee = FunctionType::get(result_type(sig), ArrayRef<Type *>(to.types).take_front(named ? to.at[named - 1].arg + 1 : 0), true);
        }
        // A symbol whose address was taken first is there already, without a type.
        Value *target = ins.op == OP_CALL_PTR ? as(values[ins.a], LAB_OBJ) : module.getNamedValue(sig.name);
        if (!target && variadic) {
            auto *fn = Function::Create(callee, Function::ExternalLinkage, sig.name, module);
            if (nounwind)
                fn->setDoesNotThrow();
            target = fn;
        }
        if (!target)
            target = declare(sig);
        if (ins.op != OP_CALL_PTR && !variadic)
            if (const LabSig *own = defined.lookup(sig.name); own && !same(*own, sig))
                if (Value *made = agree(*own, sig, args, target))
                    return made;
        result = ir.CreateCall(callee, target, args);
        to.attributes(result, sig, arm64);
        if (nounwind)
            result->setDoesNotThrow();
        if (const int at = sret(sig); at >= 0)
            return as(args[to.at[at].arg], LAB_I64);
        return sig.result == LAB_F64 ? as(result, LAB_I64) : result;
    }

    // The signatures of what this module defines, when calls are to agree
    // with them. A call may say `ptr` or `i1` where the definition says
    // `i64`, which is the same to the ABI; LLVM won't inline such a call.
    StringMap<const LabSig *> defined;

    static bool same(const LabSig &a, const LabSig &b) {
        return a.result == b.result && a.count == b.count && std::equal(a.params, a.params + a.count, b.params);
    }
    static bool scalar(uint8_t kind) {
        return kind == LAB_BOOL || kind == LAB_I64 || kind == LAB_STR || kind == LAB_OBJ || kind == LAB_ADDR || kind == LAB_F64;
    }
    // By way of a word. One that the other side says is a bool is 0 or 1 in its low byte, and can have anything above that.
    Value *convert(Value *v, uint8_t kind) {
        if (v->getType() == type(kind))
            return v;
        Value *word = as(v, LAB_I64);
        return as(kind == LAB_BOOL ? ir.CreateTrunc(word, ir.getInt8Ty()) : word, kind);
    }
    // The call as the definition has it, with each value converted, or null
    // if the two differ in more than the words' types.
    Value *agree(const LabSig &own, const LabSig &sig, ArrayRef<Value *> args, Value *target) {
        if (own.count != sig.count)
            return nullptr;
        for (unsigned i = 0; i < sig.count; ++i)
            if (own.params[i] != sig.params[i] && !(scalar(own.params[i]) && scalar(sig.params[i])))
                return nullptr;
        if (own.result != sig.result && sig.result != LAB_VOID && !(scalar(own.result) && scalar(sig.result)))
            return nullptr;
        const Params from = params(own);
        SmallVector<Value *, 6> converted;
        for (unsigned i = 0; i < args.size(); ++i) {
            // A run of stack words is one argument, the same on both sides.
            unsigned at = 0;
            while (at < sig.count && from.at[at].arg != i)
                ++at;
            converted.push_back(at < sig.count && own.params[at] != LAB_STACK ? convert(args[i], own.params[at]) : args[i]);
        }
        CallInst *made = ir.CreateCall(FunctionType::get(result_type(own), from.types, false), target, converted);
        from.attributes(made, own, arm64);
        if (nounwind)
            made->setDoesNotThrow();
        if (sig.result == LAB_VOID)
            return made;
        if (const int at = sret(own); at >= 0)
            return as(converted[from.at[at].arg], LAB_I64);
        Value *back = convert(made, sig.result);
        return sig.result == LAB_F64 ? as(back, LAB_I64) : back;
    }

    // Where a branch asks whether an object has flags, this says that it usually has none. They're the 2 bytes at 4 in one (SlObj in sloppy.h), and an
    // object that has some is a literal, is shared by tasks, has a `Weak` to it, or is waited on.
    //
    // The runtime says it at each retain and release (`intrinsics.expect`), and our optimizer puts those where they're called without that. Told nothing,
    // LLVM takes a number for one that isn't 0. It then goes on with what an object with flags needs, and the usual way through each retain and
    // release is a jump over it. This only says where to put what: either way does what it did.
    //
    // It's 4 to 1 and not more, as literals aren't rare. More made programs larger and none faster. Another struct's 2 bytes at 4 look the same here, and
    // for those it's no more than a guess.
    void say_usual(const LabFn &f, const LabInst &ins, BranchInst *made) {
        const LabInst &test = f.code[ins.a];
        if (!ours || (test.op != OP_EQ && test.op != OP_NE))
            return;
        const LabInst &flags = f.code[test.a], &zero = f.code[test.b];
        if (flags.op != OP_READ || flags.few[0] != 2 || flags.value != 4 || zero.op != OP_CONST || zero.value != 0)
            return;
        const bool none = test.op == OP_EQ; // where the branch goes first
        made->setMetadata(LLVMContext::MD_prof, MDBuilder(context).createBranchWeights(none ? 4 : 1, none ? 1 : 4));
    }

    void body(const LabFn &f) {
        Function *fn = declare(f.sig);
        if (f.sig.result == LAB_BOOL)
            fn->addRetAttr(Attribute::ZExt);
        fn->addFnAttr("probe-stack", "inline-asm");
        // See `InlineNarrow`: what's narrow is inlined before anything else is optimized.
        if (before ? before->contains(f.sig.name) : std::any_of(f.code, f.code + f.count, [&](const LabInst &ins) { return width(ins) != 0; }))
            fn->addFnAttr("lab-narrow");
        ir.SetInsertPoint(BasicBlock::Create(context, "", fn));
        DISubprogram *sp = lines ? lines->begin(fn, f) : nullptr;
        if (!sp && (lines || unwind)) {
            // A helper or an adapter with no name in a module with lines, or in `-g`'s parts, still has its unwind table, so a debugger
            // and a backtrace walk through it.
            fn->setUWTableKind(UWTableKind::Async);
            fn->addFnAttr("frame-pointer", "all");
        }
        // The parameters have no line, so the prologue a debugger skips ends where the body starts, with them in their words.
        ir.SetCurrentDebugLocation(DebugLoc());
        const Params from = params(f.sig);
        std::vector<Value *> values(f.count);
        std::vector<BasicBlock *> blocks(f.count);
        auto label = [&](size_t pc) {
            if (!blocks[pc])
                blocks[pc] = BasicBlock::Create(context);
            return blocks[pc];
        };

        // Reserve backedge destinations (including PC 0) and allocate slots
        // once per frame. Initializers still execute on each visit.
        for (size_t i = 0; i < f.count; ++i) {
            const LabInst &ins = f.code[i];
            if (ins.op == OP_SLOT)
                values[i] = ir.CreateAlloca(ir.getInt64Ty());
            if (ins.op == OP_ROOM)
                values[i] = room(ArrayType::get(ir.getInt8Ty(), ins.value));
            if (ins.target || ins.op == OP_JUMP)
                label(ins.target);
        }
        std::vector<Value *> stores;
        std::vector<SmallVector<AllocaInst *, 1>> clears;
        std::vector<DIScope *> scopes;
        // Where each loop starts, for the jump back to it: see OP_JUMP.
        std::map<size_t, DILocation *> starts;
        if (sp && f.names && f.lines) {
            std::map<std::pair<uint16_t, uint16_t>, DILexicalBlock *> made;
            scopes = lines->blocks(sp, f, made);
            stores.resize(f.count);
            clears.resize(f.count);
            lines->locals(ir, sp, f, values, stores, clears, made);
        }
        for (size_t i = 0; i < f.count; ++i) {
            // What only led to a cleanup may be gone, and leave it unreached.
            if (!blocks[i] && ir.GetInsertBlock()->getTerminator())
                label(i);
            if (blocks[i]) {
                blocks[i]->insertInto(fn);
                if (!ir.GetInsertBlock()->getTerminator())
                    ir.CreateBr(blocks[i]);
                ir.SetInsertPoint(blocks[i]);
            }
            const LabInst &ins = f.code[i];
            if (sp && ins.op != OP_ARG && !f.lines)
                ir.SetCurrentDebugLocation(DILocation::get(context, 0, 0, sp));
            else if (sp && ins.op != OP_ARG)
                DebugLines::at(ir, scopes.empty() ? sp : scopes[i], f.lines[i] || ir.getCurrentDebugLocation() ? f.lines[i] : DebugLines::first_line(f));
            Value *&v = values[i];
            auto branch = [&](Value *cond) {
                return ir.CreateCondBr(cond, blocks[ins.target], label(i + 1));
            };
            switch (ins.op) {
            case OP_ARG:
                v = fn->getArg(from.at[ins.a].arg);
                if (f.sig.params[ins.a] == LAB_STACK) v = ir.CreateAlignedLoad(ir.getInt64Ty(), at(v, 8 * from.at[ins.a].word), Align(8));
                else if (f.sig.params[ins.a] == LAB_F64) v = as(v, LAB_I64);
                break;
            case OP_ROOM: break;
            case OP_PAIR: {
                Value *pair = ir.CreateInsertValue(Constant::getNullValue(fn->getReturnType()), as(values[ins.a], f.sig.result == LAB_F64_I64 || f.sig.result == LAB_F64_F64 ? LAB_F64 : LAB_I64), 0);
                ir.CreateRet(ir.CreateInsertValue(pair, as(values[ins.b], f.sig.result == LAB_PAIR_F64 || f.sig.result == LAB_F64_F64 ? LAB_F64 : LAB_I64), 1));
                break;
            }
            case OP_CONST:
                // The only address that's a constant is null.
                if (type(ins.kind)->isPointerTy()) v = ConstantPointerNull::get(ir.getPtrTy());
                else v = ConstantInt::get(type(ins.kind), ins.value);
                break;
            case OP_LITERAL: v = literal(ins.text[0]); break;
            case OP_SLOT: ir.CreateStore(word(values[ins.a]), v); break;
            case OP_LOAD: v = ir.CreateLoad(type(ins.kind), values[ins.a]); break;
            case OP_STORE: ir.CreateStore(word(values[ins.b]), values[ins.a]); break;
            case OP_LOOP:
                if (DILocation *here = ir.getCurrentDebugLocation().get(); here && here->getLine())
                    starts[i] = here;
                break;
            case OP_DEFER_PUSH: break;
            case OP_READ: {
                auto *raw = ir.CreateAlignedLoad(ir.getIntNTy(ins.few[0] * 8), at(values[ins.a], ins.value), Align(1));
                if (ins.few[2]) raw->setAtomic(AtomicOrdering::SequentiallyConsistent), raw->setAlignment(Align(ins.few[0]));
                if (ins.kind == LAB_BOOL) v = ir.CreateICmpNE(raw, ConstantInt::get(raw->getType(), 0));
                else if (ins.kind == LAB_I64) v = ins.few[1] ? ir.CreateSExt(raw, ir.getInt64Ty()) : ir.CreateZExt(raw, ir.getInt64Ty());
                else v = ir.CreateIntToPtr(raw, ir.getPtrTy());
                break;
            }
            case OP_WRITE: {
                Value *from = values[ins.b];
                auto *as = ir.getIntNTy(ins.few[0] * 8);
                if (from->getType()->isPointerTy()) from = ir.CreatePtrToInt(from, ir.getInt64Ty());
                ir.CreateAlignedStore(ir.CreateZExtOrTrunc(from, as), at(values[ins.a], ins.value), Align(1));
                break;
            }
            case OP_OFFSET: {
                if (const unsigned width = this->width(ins)) {
                    Type *n = ir.getIntNTy(width * 8);
                    Value *x = ir.CreateTrunc(as(values[ins.a], LAB_I64), n), *y = ir.CreateTrunc(as(values[ins.b], LAB_I64), n);
                    v = ir.CreateZExt(ins.value == -1 ? ir.CreateSub(x, y) : ir.CreateAdd(x, y), ir.getInt64Ty());
                    break;
                }
                Value *by = as(values[ins.b], LAB_I64);
                if (scaled && ins.kind != LAB_I64 && ins.value > 1 && !isa<ConstantPointerNull>(values[ins.a])) {
                    v = ir.CreateGEP(ArrayType::get(ir.getInt8Ty(), uint64_t(ins.value)), values[ins.a], by);
                    break;
                }
                if (ins.value == -1) by = ir.CreateNeg(by);
                else if (ins.value != 1) by = ir.CreateMul(by, ir.getInt64(ins.value));
                v = further(values[ins.a], by, ins.kind);
                break;
            }
            case OP_SYMBOL: {
                // A function this module defines or calls already has a type.
                GlobalValue *known = module.getNamedValue(ins.text[0]);
                if (!known) {
                    auto *made = new GlobalVariable(module, ir.getInt8Ty(), false,
                        ins.value == 1 ? GlobalValue::ExternalWeakLinkage : GlobalValue::ExternalLinkage, nullptr, ins.text[0]);
                    // The runtime's, which is in the program itself. In a library, or for a variable of one, the linker would refuse this.
                    if (ins.value == 2) made->setThreadLocalMode(GlobalValue::LocalExecTLSModel);
                    known = made;
                }
                v = ins.value == 2 ? (Value *)ir.CreateThreadLocalAddress(known) : known;
                v = as(v, ins.kind);
                break;
            }
            case OP_TEXT: {
                auto *data = ConstantDataArray::getString(context, ins.text[0]);
                v = new GlobalVariable(module, data->getType(), true, GlobalValue::PrivateLinkage, data);
                v = as(v, ins.kind);
                break;
            }
            case OP_AND: case OP_OR: case OP_XOR: case OP_SHL: case OP_SHR: case OP_SAR: case OP_WMUL:
            case OP_DIV: case OP_UDIV: case OP_REM: case OP_UREM: {
                Instruction::BinaryOps op = Instruction::And;
                switch (ins.op) {
                case OP_OR: op = Instruction::Or; break;
                case OP_XOR: op = Instruction::Xor; break;
                case OP_SHL: op = Instruction::Shl; break;
                case OP_SHR: op = Instruction::LShr; break;
                case OP_SAR: op = Instruction::AShr; break;
                case OP_WMUL: op = Instruction::Mul; break;
                case OP_DIV: op = Instruction::SDiv; break;
                case OP_UDIV: op = Instruction::UDiv; break;
                case OP_REM: op = Instruction::SRem; break;
                case OP_UREM: op = Instruction::URem; break;
                }
                if (const unsigned width = this->width(ins)) {
                    // In as many bytes as the number has, as C does it for one of them. SHR, SAR, DIV and REM give one extended
                    // as they take it; of the rest, the bytes above don't matter.
                    const bool sign = ins.op == OP_SAR || (ins.op == OP_DIV || ins.op == OP_REM) && ins.few[1];
                    if (ins.op == OP_DIV) op = sign ? Instruction::SDiv : Instruction::UDiv;
                    if (ins.op == OP_REM) op = sign ? Instruction::SRem : Instruction::URem;
                    Type *n = ir.getIntNTy(width * 8);
                    Value *made = ir.CreateBinOp(op, ir.CreateTrunc(as(values[ins.a], LAB_I64), n), ir.CreateTrunc(as(values[ins.b], LAB_I64), n));
                    v = sign ? ir.CreateSExt(made, ir.getInt64Ty()) : ir.CreateZExt(made, ir.getInt64Ty());
                    break;
                }
                v = ir.CreateBinOp(op, as(values[ins.a], LAB_I64), as(values[ins.b], LAB_I64));
                break;
            }
            case OP_ULT: case OP_ULE:
                v = as(ir.CreateICmp(ins.op == OP_ULT ? CmpInst::ICMP_ULT : CmpInst::ICMP_ULE,
                    as(values[ins.a], LAB_I64), as(values[ins.b], LAB_I64)), ins.kind);
                break;
            case OP_AT: v = further(values[ins.a], ir.getInt64(ins.value), ins.kind); break;
            case OP_EXTEND: {
                Value *low = ir.CreateTrunc(as(values[ins.a], LAB_I64), ir.getIntNTy(ins.few[0] * 8));
                v = ins.value ? ir.CreateSExt(low, ir.getInt64Ty()) : ir.CreateZExt(low, ir.getInt64Ty());
                break;
            }
            case OP_FLOAT: {
                Value *x = real(values[ins.a], ins.few[0]), *y = real(values[ins.b], ins.few[0]);
                switch (ins.value) {
                case 0: v = ir.CreateFAdd(x, y); break;
                case 1: v = ir.CreateFSub(x, y); break;
                case 2: v = ir.CreateFMul(x, y); break;
                case 3: v = ir.CreateFDiv(x, y); break;
                case 4: v = ir.CreateFCmpOLT(x, y); break;
                case 5: v = ir.CreateFCmpOLE(x, y); break;
                case 6: v = ir.CreateFCmpOEQ(x, y); break;
                default: v = ir.CreateFCmpUNE(x, y); break;
                }
                v = bits(v);
                break;
            }
            case OP_CONVERT: {
                Type *to = ins.few[1] == 4 ? ir.getFloatTy() : ir.getDoubleTy();
                if (ins.value == 0) v = bits(ir.CreateSIToFP(as(values[ins.a], LAB_I64), to));
                else if (ins.value == 2) v = bits(ir.CreateFPCast(real(values[ins.a], ins.few[0]), to));
                else v = ir.CreateZExtOrTrunc(ir.CreateFPToSI(real(values[ins.a], ins.few[0]), ir.getIntNTy(ins.few[1] * 8)), ir.getInt64Ty());
                break;
            }
            case OP_SWAP: case OP_CAS: {
                Type *narrow = ir.getIntNTy(ins.few[0] * 8);
                Value *address = as(values[ins.a], LAB_OBJ), *to = ir.CreateZExtOrTrunc(as(values[ins.b], LAB_I64), narrow);
                const auto order = AtomicOrdering::SequentiallyConsistent;
                if (ins.op == OP_SWAP) v = ir.CreateAtomicRMW(ins.value ? AtomicRMWInst::Add : AtomicRMWInst::Xchg, address, to, MaybeAlign(ins.few[0]), order);
                else v = ir.CreateExtractValue(ir.CreateAtomicCmpXchg(address, ir.CreateZExtOrTrunc(as(values[ins.few[1]], LAB_I64), narrow), to, MaybeAlign(ins.few[0]), order, order), 0);
                v = ir.CreateZExt(v, ir.getInt64Ty());
                break;
            }
            case OP_TRAP: ir.CreateIntrinsic(Intrinsic::trap, ArrayRef<Type *>{}, {}); break;
            case OP_JUMP: {
                BranchInst *back = ir.CreateBr(blocks[ins.target]);
                // A loop's jump back says where it starts, as clang's for a C loop does, so what LLVM says of the loop, as its vectorizer's
                // remarks for `sloppy loops`, is at its first line rather than wherever its header ends up after rotation.
                if (auto start = starts.find(ins.target); start != starts.end() && ins.target <= i) {
                    MDNode *loop = MDNode::getDistinct(context, {nullptr, start->second});
                    loop->replaceOperandWith(0, loop);
                    back->setMetadata(LLVMContext::MD_loop, loop);
                }
                break;
            }
            case OP_LT: case OP_LE: case OP_GT: case OP_GE: case OP_EQ: case OP_NE: {
                static constexpr CmpInst::Predicate cmp[] = {
                    CmpInst::ICMP_SLT, CmpInst::ICMP_SLE, CmpInst::ICMP_SGT,
                    CmpInst::ICMP_SGE, CmpInst::ICMP_EQ, CmpInst::ICMP_NE
                };
                Value *x = values[ins.a], *y = values[ins.b];
                if (x->getType() != y->getType()) x = as(x, LAB_I64), y = as(y, LAB_I64);
                v = ir.CreateICmp(cmp[ins.op - OP_LT], x, y);
                if (ins.kind == LAB_I64) v = as(v, LAB_I64);
                break;
            }
            case OP_ADD: case OP_SUB: case OP_MUL: {
                static constexpr Intrinsic::ID checked[] = {
                    Intrinsic::sadd_with_overflow, Intrinsic::ssub_with_overflow,
                    Intrinsic::smul_with_overflow
                };
                if (ins.few[0] == 4) {
                    // Of 32 bits, as __builtin_add_overflow and the others are in C.
                    static constexpr Intrinsic::ID unsigned_checked[] = {
                        Intrinsic::uadd_with_overflow, Intrinsic::usub_with_overflow,
                        Intrinsic::umul_with_overflow
                    };
                    const bool sign = ins.few[1];
                    Value *pair = ir.CreateBinaryIntrinsic((sign ? checked : unsigned_checked)[ins.op - OP_ADD],
                        ir.CreateTrunc(as(values[ins.a], LAB_I64), ir.getInt32Ty()), ir.CreateTrunc(as(values[ins.b], LAB_I64), ir.getInt32Ty()));
                    Value *made = ir.CreateExtractValue(pair, 0);
                    v = sign ? ir.CreateSExt(made, ir.getInt64Ty()) : ir.CreateZExt(made, ir.getInt64Ty());
                    branch(ir.CreateExtractValue(pair, 1));
                    break;
                }
                Value *pair = ir.CreateBinaryIntrinsic(checked[ins.op - OP_ADD],
                    as(values[ins.a], LAB_I64), as(values[ins.b], LAB_I64));
                v = ir.CreateExtractValue(pair, 0);
                branch(ir.CreateExtractValue(pair, 1));
                break;
            }
            case OP_WHEN: say_usual(f, ins, branch(as(values[ins.a], LAB_BOOL))); break;
            case OP_UNLESS:
                say_usual(f, ins, ir.CreateCondBr(as(values[ins.a], LAB_BOOL), label(i + 1), blocks[ins.target]));
                break;
            case OP_CALL: case OP_CALL_PTR: case OP_PANIC: v = call(ins, values); break;
            case OP_PAYLOAD: {
                // Verified adjacent to an optional call. Its ID now names the tag.
                Value *pair = values[ins.a];
                values[ins.a] = as(ir.CreateExtractValue(pair, 0), LAB_I64);
                v = as(ir.CreateExtractValue(pair, 1), LAB_I64);
                break;
            }
            case OP_GUARD: branch(call(ins, values)); break;
            case OP_BYTE_AT:
                v = call(ins, values);
                branch(ir.CreateICmpSLT(v, ir.getInt64(0)));
                break;
            case OP_RETURN:
                if (f.sig.result == LAB_VOID || sret(f.sig) >= 0) ir.CreateRetVoid();
                else ir.CreateRet(as(values[ins.a], f.sig.result));
                break;
            case OP_SOME:
                ir.CreateRet(ir.CreateInsertValue(Constant::getNullValue(fn->getReturnType()),
                    values[ins.a], 1));
                break;
            case OP_NONE:
                ir.CreateRet(ConstantStruct::get(cast<StructType>(fn->getReturnType()),
                    ir.getInt64(1), ir.getInt64(0)));
                break;
            case OP_UNWIND: ir.CreateRet(Constant::getNullValue(fn->getReturnType())); break;
            default: llvm_unreachable("invalid verified opcode");
            }
            // A local's word is written once its value is made, before a check that may branch away.
            if (!stores.empty() && stores[i] && v && (v->getType()->isPointerTy() || v->getType()->isIntegerTy() || v->getType()->isDoubleTy())) {
                IRBuilder<NoFolder> here(context);
                if (Instruction *end = ir.GetInsertBlock()->getTerminator()) here.SetInsertPoint(end);
                else here.SetInsertPoint(ir.GetInsertBlock());
                here.SetCurrentDebugLocation(ir.getCurrentDebugLocation());
                Value *word = v->getType()->isPointerTy() ? here.CreatePtrToInt(v, here.getInt64Ty())
                            : v->getType()->isDoubleTy() ? here.CreateBitCast(v, here.getInt64Ty())
                            : v->getType()->isIntegerTy(64) ? v : here.CreateZExt(v, here.getInt64Ty());
                here.CreateStore(word, stores[i]);
            }
            // And emptied once something has moved it out.
            if (!clears.empty() && !clears[i].empty()) {
                IRBuilder<NoFolder> here(context);
                if (Instruction *end = ir.GetInsertBlock()->getTerminator()) here.SetInsertPoint(end);
                else here.SetInsertPoint(ir.GetInsertBlock());
                here.SetCurrentDebugLocation(ir.getCurrentDebugLocation());
                for (AllocaInst *word : clears[i])
                    here.CreateStore(here.getInt64(0), word);
            }
        }
        ir.SetCurrentDebugLocation(DebugLoc());
        if (ours)
            mark_tails(*fn);
    }
};

} // namespace

// For the lab, what's in a module after optimization, beside what LAB_LLVM_DUMP=DIR keeps of it before:
//   LAB_LLVM_DUMP=DIR       also DIR/<object name>.opt.bc, the module as optimized, before machine code
//   LAB_LLVM_REMARKS=DIR    what LLVM's passes say of each module as they optimize it, as YAML in DIR/<object name>.remarks.yaml:
//                           the passes LAB_LLVM_REMARKS_PASSES names (a regular expression; by default loop-vectorize), with each
//                           remark's function, and its file and line where the build has line tables (`-g`)
// A part kept from an earlier build isn't optimized again, so it says nothing: these want an empty cache.
static std::string lab_file(const char *setting, StringRef object, StringRef suffix) {
    const char *dir = std::getenv(setting);
    if (!dir || !*dir || object.empty())
        return "";
    return std::string(dir) + "/" + sys::path::filename(object).str() + suffix.str();
}

// In an optimized build, lab_retain and lab_release of nothing, or of a literal (each lab_str_ global points to an immortal SlString),
// change nothing. sloppy.h's sl_retain and sl_release are inlined into C, where clang folds a null test away and a literal's
// flags test is one compare, but these are calls to another part, which LLVM can't see into: an `x = None` or a moved-from slot that's
// released after, or a literal given where a string is owned, is a call that only returns. Each phi or select is followed a few deep.
struct DropIdleCounts : PassInfoMixin<DropIdleCounts> {
    static bool idle(Value *v, unsigned depth) {
        v = v->stripPointerCasts();
        if (isa<ConstantPointerNull>(v))
            return true;
        if (auto *cast = dyn_cast<IntToPtrInst>(v))
            v = cast->getOperand(0);
        if (auto *load = dyn_cast<LoadInst>(v)) {
            auto *global = dyn_cast<GlobalVariable>(load->getPointerOperand()->stripPointerCasts());
            return global && global->getName().starts_with("lab_str_");
        }
        if (depth == 0)
            return false;
        if (auto *phi = dyn_cast<PHINode>(v)) {
            for (Value *in : phi->incoming_values())
                if (in == phi || !idle(in, depth - 1))
                    return false;
            return true;
        }
        if (auto *select = dyn_cast<SelectInst>(v))
            return idle(select->getTrueValue(), depth - 1) && idle(select->getFalseValue(), depth - 1);
        return false;
    }
    PreservedAnalyses run(Function &f, FunctionAnalysisManager &) {
        bool changed = false;
        for (BasicBlock &block : f)
            for (Instruction &i : make_early_inc_range(block))
                if (auto *call = dyn_cast<CallInst>(&i))
                    if (Function *callee = call->getCalledFunction())
                        if (call->arg_size() == 1 && (callee->getName() == "lab_retain" || callee->getName() == "lab_release") &&
                            idle(call->getArgOperand(0), 3)) {
                            call->eraseFromParent();
                            changed = true;
                        }
        return changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
    }
};

// Keeps LLVM's ipsccp from a mistake that LLVM 21 to 23 have, with functions that call themselves and pass one of their own parameters in another's
// place, as `fn last(n: int, a: int, b: int)` does with `last(n - 1, b, 0)`. After a first call of `last(n, 1, 1)`, it took `a` for 1 everywhere.
//
// ipsccp works out what a parameter can be from every call of its function, and looks at an instruction again when something it uses has changed. While
// it goes over a block for the first time, it leaves out what's in the same block and doesn't come before the instruction it's at, as it gets there
// anyway (SCCPInstVisitor::pushToWorkList). But that leaves out the instruction it's at as well. Here that's the call: it's what says that `b` can be 0
// too, and it's not looked at again for what that makes of `a`.
//
// An instruction can only change what it uses itself if it's a call of its own function that passes one of its parameters, and in the parameter's own
// place that changes nothing. So where it's in another's, such a call gets a copy of it, made right in front of the call. The copy is what uses the
// parameter then. It comes before the call, so it's looked at again, and after it the call, as what that passes has changed. The passes after ipsccp take
// the copies away. It's what runs right in front of ipsccp, as the ones before it would do so too. Only a release's functions are their part's own
// (InternalLinkage), and ipsccp takes the parameters of others for unknown, so no other build has this.
struct CopyHandedOn : PassInfoMixin<CopyHandedOn> {
    PreservedAnalyses run(Module &module, ModuleAnalysisManager &) {
        bool changed = false;
        for (Function &f : module) {
            if (f.isDeclaration() || !f.hasLocalLinkage())
                continue;
            SmallVector<CallBase *, 8> calls; // of the function by itself
            for (User *user : f.users())
                if (auto *call = dyn_cast<CallBase>(user); call && call->getCalledFunction() == &f && call->getFunction() == &f)
                    calls.push_back(call);
            for (CallBase *call : calls)
                for (Use &passed : call->args())
                    if (auto *own = dyn_cast<Argument>(passed); own && own->getArgNo() != call->getArgOperandNo(&passed)) {
                        passed.set(CastInst::Create(Instruction::BitCast, own, own->getType(), "", call->getIterator()));
                        changed = true;
                    }
        }
        return changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
    }
};

// A function with narrow operations (ABI 12) is one of the compiler's for arithmetic on a number narrower than a word, whose words it takes
// and gives. Seen alone, InstCombine widens its operations back to 64 bits, on what it truncates; inlined first, where it's used, the
// numbers stay as narrow as C's are, phis too, and loops on them use 32-bit registers and small constants, as they do for C.
struct InlineNarrow : PassInfoMixin<InlineNarrow> {
    PreservedAnalyses run(Module &module, ModuleAnalysisManager &analyses) {
        bool found = false;
        for (Function &f : module)
            if (!f.isDeclaration() && f.hasFnAttribute("lab-narrow") && !f.hasFnAttribute(Attribute::NoInline)) {
                f.removeFnAttr("lab-narrow");
                f.addFnAttr(Attribute::AlwaysInline);
                found = true;
            }
        return found ? AlwaysInlinerPass(false).run(module, analyses) : PreservedAnalyses::all();
    }
};

// The passes of `mode`, then machine code into `output`. It's `none`, one of LLVM's default pipelines, `O0` to `O2`, or `light`, or else passes by
// name, as `opt -passes` takes them, where lab-narrow is InlineNarrow and lab-idle DropIdleCounts. `object` names it, for the lab's files above.
static bool lower(Module &module, TargetMachine &machine, StringRef mode, raw_pwrite_stream &output,
                  std::string &error, double *optimizing, function_ref<void(Module &)> optimized = nullptr,
                  StringRef object = "") {
    auto clock = std::chrono::steady_clock::now();
#if LLVM_VERSION_MAJOR >= 22
    LLVMRemarkFileHandle remarks;
#else
    std::unique_ptr<ToolOutputFile> remarks;
#endif
    if (std::string file = lab_file("LAB_LLVM_REMARKS", object, ".remarks.yaml"); !file.empty() && mode != "none") {
        const char *passes = std::getenv("LAB_LLVM_REMARKS_PASSES");
        auto made = setupLLVMOptimizationRemarks(module.getContext(), file, passes && *passes ? passes : "loop-vectorize", "yaml", false);
        if (!made) {
            error = "LAB_LLVM_REMARKS: " + toString(made.takeError());
            return false;
        }
        remarks = std::move(*made);
    }
    if (mode != "none") {
        LoopAnalysisManager loops;
        FunctionAnalysisManager functions;
        CGSCCAnalysisManager scc;
        ModuleAnalysisManager modules;
        PassBuilder builder(&machine);
        builder.registerModuleAnalyses(modules);
        builder.registerCGSCCAnalyses(scc);
        builder.registerFunctionAnalyses(functions);
        builder.registerLoopAnalyses(loops);
        builder.crossRegisterProxies(loops, functions, scc, modules);
        ModulePassManager pipeline;
        if (mode == "O0") {
            pipeline = builder.buildO0DefaultPipeline(OptimizationLevel::O0);
        } else if (mode == "O1" || mode == "O2") {
            if (mode == "O2")
                builder.registerPeepholeEPCallback([](FunctionPassManager &passes, OptimizationLevel) { passes.addPass(DropIdleCounts()); });
            builder.registerPipelineEarlySimplificationEPCallback([](ModulePassManager &passes, OptimizationLevel, ThinOrFullLTOPhase) { passes.addPass(CopyHandedOn()); });
            pipeline.addPass(InlineNarrow());
            pipeline.addPass(builder.buildPerModuleDefaultPipeline(
                mode == "O1" ? OptimizationLevel::O1 : OptimizationLevel::O2));
        } else {
            builder.registerPipelineParsingCallback([](StringRef name, ModulePassManager &passes, ArrayRef<PassBuilder::PipelineElement>) {
                if (name == "lab-narrow")
                    passes.addPass(InlineNarrow());
                return name == "lab-narrow";
            });
            builder.registerPipelineParsingCallback([](StringRef name, FunctionPassManager &passes, ArrayRef<PassBuilder::PipelineElement>) {
                if (name == "lab-idle")
                    passes.addPass(DropIdleCounts());
                return name == "lab-idle";
            });
            if (auto err = builder.parsePassPipeline(pipeline, mode == "light" ? "function(mem2reg,simplifycfg)" : mode)) {
                error = toString(std::move(err));
                return false;
            }
        }
        pipeline.run(module, modules);
    }
    if (remarks) {
        remarks->keep();
#if LLVM_VERSION_MAJOR >= 22
        remarks.finalize();
#else
        module.getContext().setLLVMRemarkStreamer(nullptr);
        module.getContext().setMainRemarkStreamer(nullptr);
        remarks->os().flush();
#endif
    }
    if (std::string file = lab_file("LAB_LLVM_DUMP", object, ".opt.bc"); !file.empty()) {
        std::error_code dumped;
        raw_fd_ostream kept(file, dumped);
        if (!dumped)
            WriteBitcodeToFile(module, kept);
    }
    if (optimized)
        optimized(module);
    if (optimizing)
        *optimizing = since(clock);
    legacy::PassManager passes;
    if (machine.addPassesToEmitFile(passes, output, nullptr, CodeGenFileType::ObjectFile)) {
        error = "object emission not supported";
        return false;
    }
    passes.run(module);
    return true;
}

static int emitModule(const LabModule *input, const char *path, char *error, size_t capacity,
                      StringRef mode) {
    auto fail = [&](const std::string &detail) {
        if (error && capacity)
            std::snprintf(error, capacity, "LLVM: %s", detail.c_str());
        return 1;
    };
    if (!input || input->version != 12 || input->inst_size != sizeof(LabInst))
        return fail("incompatible lab ABI");

    const bool optimized = mode != "none" && mode != "O0" && mode != "light" && mode != "bitcode"; // what it doesn't know, `lower` says
    llvm_args();
    auto clock = std::chrono::steady_clock::now();
    X86 target(optimized ? CodeGenOptLevel::Default : CodeGenOptLevel::None);
    if (!target.machine)
        return fail(target.error);
    Writer writer;
    writer.narrowed = optimized;
    writer.arm64 = target.triple.isAArch64();
    writer.module.setTargetTriple(TRIPLE_ARG(target.triple));
    writer.module.setDataLayout(target.machine->createDataLayout());
    std::vector<uint32_t> all(input->count);
    for (size_t i = 0; i < input->count; ++i)
        all[i] = uint32_t(i);
    if (DebugLines::wanted(*input, all))
        writer.lines = std::make_unique<DebugLines>(writer.module, *input);
    for (size_t i = 0; i < input->count; ++i)
        writer.declare(input->functions[i].sig);
    for (size_t i = 0; i < input->count; ++i)
        writer.body(input->functions[i]);
    if (writer.lines)
        writer.lines->finish();

    std::string detail;
    raw_string_ostream diagnostics(detail);
    if (llvm_verify() && verifyModule(writer.module, &diagnostics))
        return fail(detail);
    size_t instructions = 0;
    for (size_t i = 0; i < input->count; ++i)
        instructions += input->functions[i].count;
    double built = since(clock), optimizing = 0;
    // LAB_LLVM_DUMP=DIR keeps each module, unoptimized, as DIR/<object name>.bc.
    if (const char *dump = std::getenv("LAB_LLVM_DUMP")) {
        std::string name = path, base = name.substr(name.rfind('/') + 1);
        std::error_code dumped;
        raw_fd_ostream file(std::string(dump) + "/" + base + ".bc", dumped);
        if (!dumped)
            WriteBitcodeToFile(writer.module, file);
        since(clock);
    }

    std::error_code ec;
    raw_fd_ostream output(path, ec);
    if (ec)
        return fail(ec.message());
    if (mode == "bitcode") {
        // Let lld see the C adapters and their callers in the same optimization.
        WriteBitcodeToFile(writer.module, output);
    } else if (!lower(writer.module, *target.machine, mode, output, detail, &optimizing, nullptr, path)) {
        return fail(detail);
    }
    output.close();
    if (timing())
        std::fprintf(stderr, "llvm: %s functions=%zu instructions=%zu build_ms=%.0f opt_ms=%.0f codegen_ms=%.0f\n",
            path, size_t(input->count), instructions, built, optimizing, since(clock));
    if (output.has_error()) {
        ec = output.error();
        output.clear_error();
        return fail(ec.message());
    }
    return 0;
}

extern "C" int lab_emit(const LabModule *input, const char *path, char *error, size_t capacity) {
    const char *setting = std::getenv("LAB_LLVM_PIPELINE");
    return emitModule(input, path, error, capacity, setting ? setting : "none");
}

// For the lab, what's left to LLVM in a release:
//   LAB_LLVM_RELEASE_PIPELINE=PASSES   what's run in place of O2, as `lower` takes it: `function(mem2reg)` after an optimizer of our own
//   LAB_LLVM_CODEGEN=0 to 3            how much is done for machine code, 2 (CodeGenOptLevel::Default) otherwise. Only in parts.
// With LAB_LLVM_IMPORT=-1 nothing of the runtime is there to inline either: see import_limit.
static const char *release_passes() {
    const char *passes = std::getenv("LAB_LLVM_RELEASE_PIPELINE");
    return passes && *passes ? passes : "O2";
}

extern "C" int lab_emit_release(const LabModule *input, const char *path, char *error, size_t capacity) {
    return emitModule(input, path, error, capacity, release_passes());
}

// A release build in parts. Small functions go with their main caller, and
// each group goes in one of the pair of parts its first function's name
// hashes to, so an edit moves few functions and a part doesn't depend on
// thread or map order.
// A part also gets copies of the leaves it calls from other parts, as
// available_externally, so they can still be inlined; their code is written
// once, by the part they belong to. Each part is optimized and written on a
// thread of its own, with its own context, and the object can be kept under a
// hash of its IR, this writer and the LLVM it was built with.
namespace {

uint64_t fnv(StringRef text) {
    uint64_t hash = 1469598103934665603ull;
    for (unsigned char c : text)
        hash = (hash ^ c) * 1099511628211ull;
    return hash;
}

// The hash a name is placed and ordered by. LAB_LLVM_SALT=N, for the lab only, mixes N into it, as if every function had been
// renamed: what a build's speed owes to where its names happened to put its code shows as the spread over a few salts.
uint64_t salt() {
    static const uint64_t value = uint64_t(std::strtoull(std::getenv("LAB_LLVM_SALT") ? std::getenv("LAB_LLVM_SALT") : "0", nullptr, 10));
    return value;
}

uint64_t name_hash(StringRef text) {
    uint64_t hash = fnv(text);
    return salt() ? (hash ^ salt()) * 0x9E3779B97F4A7C15ull : hash;
}

std::string hex(ArrayRef<uint8_t> bytes) {
    static const char digits[] = "0123456789abcdef";
    std::string out;
    for (uint8_t b : bytes)
        out += digits[b >> 4], out += digits[b & 15];
    return out;
}

// The GNU build ID of the loaded object that holds `address`, in hex, or empty if it has none.
static std::string build_id_of(const void *address) {
    struct Find {
        uintptr_t address;
        std::string id;
    } find{uintptr_t(address), ""};
    dl_iterate_phdr([](dl_phdr_info *info, size_t, void *data) -> int {
        auto *find = static_cast<Find *>(data);
        bool here = false;
        for (int i = 0; i < info->dlpi_phnum; ++i) {
            const ElfW(Phdr) &header = info->dlpi_phdr[i];
            uintptr_t start = info->dlpi_addr + header.p_vaddr;
            if (header.p_type == PT_LOAD && find->address >= start && find->address < start + header.p_memsz)
                here = true;
        }
        if (!here)
            return 0;
        for (int i = 0; i < info->dlpi_phnum; ++i) {
            const ElfW(Phdr) &header = info->dlpi_phdr[i];
            if (header.p_type != PT_NOTE)
                continue;
            const char *at = (const char *)(info->dlpi_addr + header.p_vaddr), *end = at + header.p_memsz;
            while (at + sizeof(ElfW(Nhdr)) <= end) {
                const auto *note = (const ElfW(Nhdr) *)at;
                const char *name = at + sizeof(ElfW(Nhdr));
                const unsigned char *desc = (const unsigned char *)name + ((note->n_namesz + 3) & ~3u);
                if (note->n_type == NT_GNU_BUILD_ID && note->n_namesz == 4 && std::memcmp(name, "GNU", 4) == 0) {
                    find->id = hex(ArrayRef<uint8_t>(desc, note->n_descsz));
                    return 1;
                }
                at = (const char *)desc + ((note->n_descsz + 3) & ~3u);
            }
        }
        return 1;
    }, &find);
    return find.id;
}

// What an object depends on besides its IR: the bytes of this writer, and
// which LLVM it runs. Empty if either can't be found, and then nothing is kept.
const std::string &identity() {
    static const std::string id = []() -> std::string {
        Dl_info self, llvm;
        if (!dladdr((void *)&lab_emit_release_parts, &self) || !self.dli_fname)
            return "";
        if (!dladdr((void *)&LLVMContextCreate, &llvm) || !llvm.dli_fname)
            return "";
        // 2: lowered functions are named for what they are, not numbered (round 34).
        // 3: parts are planned over the functions in an order of their names, and instances and lambdas are named by 64 bits (round 35).
        // 4: a lambda goes with what makes it, groups are placed in pairs of parts by size, a part is laid out in call order and its
        // functions start at cache lines (round 35, layout).
        std::string out = "lab-release-4 " LLVM_VERSION_STRING " ";
        // LLVM linked into this writer (kit/build.sh with KIT_LLVM): the writer's build ID, which its linker made from all its 55 MB, stands
        // for them and for LLVM, so they aren't read and hashed on every build, and a kit moved elsewhere keeps its parts.
        if (std::strcmp(llvm.dli_fname, self.dli_fname) == 0) {
            std::string built = build_id_of((void *)&lab_emit_release_parts);
            if (!built.empty())
                return out + "build-id " + built;
        }
        auto bytes = MemoryBuffer::getFile(self.dli_fname, false, false, true);
        struct stat info;
        if (!bytes || stat(llvm.dli_fname, &info) != 0)
            return "";
        out += hex(BLAKE3::hash(arrayRefFromStringRef((*bytes)->getBuffer())));
        if (std::strcmp(llvm.dli_fname, self.dli_fname) != 0)
            out += " " + std::string(llvm.dli_fname) + " " + std::to_string(info.st_size) + " " +
                std::to_string(info.st_mtim.tv_sec) + "." + std::to_string(info.st_mtim.tv_nsec);
        return out;
    }();
    return id;
}

// A kept object ends with the BLAKE3 hash of what comes before it and a
// marker, so a truncated or damaged one reads as missing.
const char marker[8] = {'s', 'l', 'o', 'p', 'o', 'b', 'j', '1'};

bool load(const std::string &file, SmallVectorImpl<char> &object) {
    auto bytes = MemoryBuffer::getFile(file, false, false, true);
    if (!bytes)
        return false;
    StringRef all = (*bytes)->getBuffer();
    if (all.size() < 40 || all.take_back(8) != StringRef(marker, 8))
        return false;
    StringRef body = all.drop_back(40);
    auto digest = BLAKE3::hash(arrayRefFromStringRef(body));
    if (std::memcmp(digest.data(), all.data() + body.size(), 32) != 0)
        return false;
    object.assign(body.begin(), body.end());
    utimensat(AT_FDCWD, file.c_str(), nullptr, 0); // used now, which pruning goes by
    return true;
}

// Under a name of its own first, so a build reading it never sees part of one.
void keep(const std::string &file, ArrayRef<char> object) {
    static std::atomic<unsigned> serial;
    std::string temporary = file + ".tmp." + std::to_string(getpid()) + "." + std::to_string(serial++);
    {
        std::error_code ec;
        raw_fd_ostream out(temporary, ec);
        if (ec)
            return;
        auto digest = BLAKE3::hash(arrayRefFromStringRef(StringRef(object.data(), object.size())));
        out.write(object.data(), object.size());
        out.write((const char *)digest.data(), digest.size());
        out.write(marker, sizeof marker);
        out.close();
        if (out.has_error()) {
            out.clear_error();
            std::remove(temporary.c_str());
            return;
        }
    }
    if (std::rename(temporary.c_str(), file.c_str()) != 0)
        std::remove(temporary.c_str());
}

// Keeps the cache under a gigabyte, by removing
// what was used longest ago. A hit counts as a use. Leftovers of a writer
// that was stopped go after an hour.
void prune(const char *cache) {
    constexpr uint64_t most = 1ull << 30, enough = 3 * (most / 4);
    struct Entry { sys::TimePoint<> used; uint64_t size; std::string path; };
    std::vector<Entry> entries;
    uint64_t total = 0;
    auto now = std::chrono::system_clock::now();
    std::error_code ec;
    for (sys::fs::directory_iterator it(cache, ec), end; it != end && !ec; it.increment(ec)) {
        auto status = it->status();
        if (!status || status->type() != sys::fs::file_type::regular_file)
            continue;
        StringRef name = sys::path::filename(it->path());
        if (name.contains(".tmp.")) {
            if (now - status->getLastModificationTime() > std::chrono::hours(1))
                sys::fs::remove(it->path());
            continue;
        }
        if (!name.ends_with(".o"))
            continue;
        entries.push_back({status->getLastModificationTime(), status->getSize(), it->path()});
        total += status->getSize();
    }
    if (total <= most)
        return;
    std::sort(entries.begin(), entries.end(), [](const Entry &a, const Entry &b) {
        return a.used != b.used ? a.used < b.used : a.path < b.path;
    });
    for (const Entry &e : entries) {
        if (total <= enough)
            break;
        if (!sys::fs::remove(e.path))
            total -= e.size;
    }
}

bool save(const char *path, ArrayRef<char> object, std::string &error) {
    std::error_code ec;
    raw_fd_ostream out(path, ec);
    if (ec) {
        error = ec.message();
        return false;
    }
    out.write(object.data(), object.size());
    out.close();
    if (out.has_error()) {
        error = out.error().message();
        out.clear_error();
        return false;
    }
    return true;
}

unsigned threads(size_t parts) {
    if (const char *setting = std::getenv("LAB_LLVM_THREADS"))
        return std::max(1, std::atoi(setting));
    cpu_set_t set;
    unsigned cpus = sched_getaffinity(0, sizeof set, &set) == 0 ? CPU_COUNT(&set) : 1;
    return std::max(1u, std::min<unsigned>(cpus, parts));
}

// The stack each of them gets, which is what a program's first thread has. How much one gets that isn't told is up to the C library, and musl's 128 KB is
// too little for LLVM: optimizing a function of a few hundred blocks ran past the end of it.
const std::optional<unsigned> thread_stack = 8 << 20;

// What an object of the link defines that never changes once the program has
// started: a symbol in .rodata or .data.rel.ro, as its bytes, with the pointers
// in it as other symbols plus an addend. Units, literals and their tables are.
struct Datum {
    std::string bytes;
    std::vector<std::tuple<uint64_t, std::string, int64_t>> refs;
    uint64_t align = 1;
};

struct Plan {
    std::vector<std::vector<uint32_t>> own;    // by part, in the order they're laid out (layout)
    std::vector<std::vector<uint32_t>> copies; // of others' leaves that a part calls
    std::vector<size_t> weight;                // instructions owned, by part
    std::vector<bool> shared;                  // by function: another part refers to it
    StringMap<double> sites;                   // calls by name to functions outside the program
};

double setting(const char *name, double otherwise) {
    const char *text = std::getenv(name);
    return text ? std::atof(text) : otherwise;
}

// Whether a function is a lambda's body or its entry, named by its code.
bool lambda(const char *name) {
    StringRef text(name ? name : "");
    return text.starts_with("lab_fn_lambda_ir_") || text.starts_with("lambda_ir_");
}

// Which part each function goes in. A small function goes with the caller
// that calls it most, and one called from just one place with that caller,
// as long as their group stays small, so most of what LLVM would inline is
// in the same part. One nothing calls by name and just one function refers
// to, directly or through constant data, such as a lambda's body and what
// makes it, goes with that one in the same way, so a loop that calls a
// lambda can have it inlined. A group is named by its first function, the
// one of it that none of the others calls, and goes in one of the pair of
// parts that name hashes to (below). `top` says each function's group by its
// first; `rank`, for each first, where its group goes among the part's.
std::vector<uint32_t> owners(const LabModule &input, size_t parts, const StringMap<uint32_t> &index,
                             const std::vector<std::vector<std::pair<uint32_t, uint32_t>>> &callers,
                             const std::vector<std::vector<uint32_t>> &takers,
                             std::vector<std::array<uint32_t, 3>> &rank, std::vector<uint32_t> &top) {
    const size_t n = input.count;
    size_t total = 0;
    for (size_t i = 0; i < n; ++i)
        total += input.functions[i].count;
    static const double small = setting("LAB_LLVM_GROUP", 100);
    static const double least = setting("LAB_LLVM_GROUPMIN", 2000);
    static const bool taken = setting("LAB_LLVM_TAKEN", 1) != 0;
    static const bool heaviest_leads = std::getenv("LAB_LLVM_LEAD") && std::string(std::getenv("LAB_LLVM_LEAD")) == "heaviest";
    const size_t cap = std::max<size_t>(total / (parts * 4), size_t(least));
    std::vector<uint32_t> group(n), size(n);
    std::vector<uint8_t> joined(n);
    for (size_t i = 0; i < n; ++i)
        group[i] = uint32_t(i), size[i] = uint32_t(input.functions[i].count);
    auto find = [&](uint32_t i) {
        while (group[i] != i)
            i = group[i] = group[group[i]];
        return i;
    };
    std::vector<uint32_t> order(n);
    for (size_t i = 0; i < n; ++i)
        order[i] = uint32_t(i);
    std::stable_sort(order.begin(), order.end(), [&](uint32_t a, uint32_t b) {
        return input.functions[a].count < input.functions[b].count;
    });
    for (uint32_t j : order) {
        // A function called once, from one place, goes with its caller up
        // to a larger size, as LLVM inlines such a one if it can see it.
        // Without a limit the groups grow, and a large program's parts with
        // them, for little more.
        static const double joins = setting("LAB_LLVM_ONCE", 300);
        // A trace or share walk is named in a table of them, and goes with its drop (below), not with what holds the table.
        StringRef name(input.functions[j].sig.name ? input.functions[j].sig.name : "");
        const bool held = taken && callers[j].empty() && takers[j].size() == 1 && !name.starts_with("trace_") && !name.starts_with("share_");
        const bool once = input.functions[j].count <= joins &&
            ((callers[j].size() == 1 && callers[j][0].second == 1) || held);
        if (input.functions[j].count > small && !once)
            continue;
        // The caller with the most calls, and of those one that isn't a lambda, whose name changes with its code, and then the first.
        uint32_t best = held ? takers[j][0] : UINT32_MAX, most = 0;
        bool settled = false;
        for (auto [caller, calls] : callers[j]) {
            bool stable = !lambda(input.functions[caller].sig.name);
            if (calls > most || (calls == most && stable && !settled))
                best = caller, most = calls, settled = stable;
        }
        if (best == UINT32_MAX)
            continue;
        uint32_t x = find(j), y = find(best);
        if (x != y && size[x] + size[y] <= cap) {
            if (x > y)
                std::swap(x, y);
            group[y] = x, size[x] += size[y];
            joined[j] = 1;
        }
    }
    // Each function joined the group of one that calls or makes it, so just one of a group joined none: its first. It, or with
    // LAB_LLVM_LEAD=heaviest the heaviest, the first of equals, names its group.
    std::vector<uint32_t> lead(n, UINT32_MAX);
    for (size_t i = 0; i < n; ++i) {
        uint32_t g = find(uint32_t(i)), &h = lead[g];
        if (heaviest_leads ? h == UINT32_MAX || input.functions[i].count > input.functions[h].count : !joined[i])
            h = uint32_t(i);
    }
    top.assign(n, 0);
    for (size_t i = 0; i < n; ++i)
        top[i] = lead[find(uint32_t(i))];
    // A group led by a drop, `lab_drop_X`, or its trace or share walk, `trace_lab_drop_X` or `share_lab_drop_X`, which nothing
    // calls by name, goes with the group of what the drop is for, `lab_fn_X` (a lambda's body, an instance) or `X`, so a lambda
    // renamed when its code changes writes again the part it was in and the part it goes to, not three of each.
    std::vector<uint32_t> owner(n), unit(n);
    // The function of a group that none of the others calls comes first in it, its groups in the order of what placed them: the group
    // itself, or the one whose drop it is, after it. Functions are in an order of their names, so these are indices.
    rank.assign(n, {UINT32_MAX, 0, 0});
    for (size_t i = 0; i < n; ++i) {
        uint32_t first = top[i];
        unit[i] = first;
        if (!joined[i])
            rank[i] = {first, 0, first};
        StringRef name(input.functions[first].sig.name ? input.functions[first].sig.name : "");
        if (!callers[first].empty())
            continue;
        if (!name.consume_front("trace_"))
            name.consume_front("share_");
        if (!name.consume_front("lab_drop_"))
            continue;
        auto found = index.find(("lab_fn_" + name).str());
        if (found == index.end())
            found = index.find(name);
        if (found != index.end()) {
            uint32_t to = lead[find(found->second)];
            unit[i] = to;
            if (!joined[i])
                rank[i] = {to, 1, first};
        }
    }
    // A group and the drops that go with it are placed together, by the name of the group's first function: its hash picks a pair of
    // parts. The pair's heavy groups, of LAB_LLVM_HEAVY (500) instructions or more, in an order of their names, are cut in two where
    // half their instructions are on either side; a light one goes to the side another bit of the hash says. Hashing alone left the
    // largest part twice the median, as a few heavy groups fell together; cut so, the heavy ones even out, while a light group, as
    // most code is, never moves for another's edit, and a heavy one only between the two parts of a pair, and only one near the cut.
    // LAB_LLVM_SPREAD=K cuts K parts so; 1 places each group in the part its name hashes to.
    static const size_t spread = size_t(std::max(1.0, setting("LAB_LLVM_SPREAD", 2)));
    static const uint64_t heavy = uint64_t(setting("LAB_LLVM_HEAVY", 500));
    const size_t k = parts % spread == 0 && parts >= 2 * spread ? spread : 1, buckets = parts / k;
    std::vector<uint64_t> weight(n);
    for (size_t i = 0; i < n; ++i)
        weight[unit[i]] += input.functions[i].count;
    std::vector<uint32_t> part(n);
    std::vector<std::vector<uint32_t>> bucket(buckets);
    for (size_t u = 0; u < n; ++u)
        if (unit[u] == u)
            bucket[name_hash(input.functions[u].sig.name) % buckets].push_back(uint32_t(u));
    for (size_t b = 0; b < buckets; ++b) {
        // Functions are in an order of their names' hashes, so the units of a bucket are already in that order.
        uint64_t total = 0, before = 0;
        for (uint32_t u : bucket[b])
            if (weight[u] >= heavy)
                total += weight[u];
        for (uint32_t u : bucket[b]) {
            if (weight[u] < heavy) {
                part[u] = uint32_t(b * k + (name_hash(input.functions[u].sig.name) >> 40) % k);
                continue;
            }
            // The side its middle falls on.
            uint64_t middle = 2 * before + weight[u];
            part[u] = uint32_t(b * k + std::min<uint64_t>(k - 1, middle * k / (2 * total)));
            before += weight[u];
        }
    }
    for (size_t i = 0; i < n; ++i)
        owner[i] = part[unit[i]];
    return owner;
}

// The order a part's functions are written in, and so laid out in the executable: from the first of each group, in the order `rank`
// gives, what it refers to in the part, depth first in the order of its code, so a callee or a lambda follows what calls or makes
// it. The order depends on the part's own code and names alone, not on the order the compiler found functions in, nor on other parts.
// LAB_LLVM_LAYOUT=name keeps an order of names.
void layout(std::vector<std::vector<uint32_t>> &own, const std::vector<uint32_t> &owner,
            const std::vector<std::array<uint32_t, 3>> &rank, const std::vector<std::vector<uint32_t>> &uses) {
    static const bool by_name = std::getenv("LAB_LLVM_LAYOUT") && std::string(std::getenv("LAB_LLVM_LAYOUT")) == "name";
    if (by_name)
        return;
    std::vector<uint8_t> placed(owner.size());
    std::vector<uint32_t> stack, roots, ordered;
    for (size_t p = 0; p < own.size(); ++p) {
        roots.clear(), ordered.clear();
        for (uint32_t i : own[p])
            if (rank[i][0] != UINT32_MAX)
                roots.push_back(i);
        std::sort(roots.begin(), roots.end(), [&](uint32_t a, uint32_t b) {
            return rank[a] != rank[b] ? rank[a] < rank[b] : a < b;
        });
        for (uint32_t i : own[p])
            if (rank[i][0] == UINT32_MAX)
                roots.push_back(i); // reached from a first one, unless the call graph changed under the groups
        for (uint32_t root : roots) {
            stack.assign(1, root);
            while (!stack.empty()) {
                uint32_t f = stack.back();
                stack.pop_back();
                if (placed[f])
                    continue;
                placed[f] = 1;
                ordered.push_back(f);
                const std::vector<uint32_t> &next = uses[f];
                for (size_t k = next.size(); k-- > 0;)
                    if (owner[next[k]] == p && !placed[next[k]])
                        stack.push_back(next[k]);
            }
        }
        own[p].swap(ordered);
    }
}

// Which part each function goes in, and so which functions a part has.
Plan plan(const LabModule &input, size_t parts, const StringMap<Datum> *data, std::string &error) {
    const size_t n = input.count;
    Plan out;
    out.own.resize(parts), out.weight.resize(parts);
    StringMap<uint32_t> index;
    for (size_t i = 0; i < n; ++i) {
        const LabFn &f = input.functions[i];
        if (!index.try_emplace(f.sig.name, uint32_t(i)).second) {
            error = std::string("two definitions of ") + f.sig.name;
            return out;
        }
    }
    // Who calls each function, and how often, in module order; which of the
    // program's functions each refers to, by a call or its address; and how
    // often the program calls each function it doesn't define. Names are
    // looked up once, here, on threads for a large program.
    std::vector<std::vector<std::pair<uint32_t, uint32_t>>> called(n), callers(n);
    std::vector<std::vector<uint32_t>> refers(n), uses(n), symbols(n); // uses: what each refers to, in the order of its code
    auto scan = [&](size_t from, size_t to, StringMap<double> &sites) {
        std::vector<uint32_t> callees;
        for (size_t i = from; i < to; ++i) {
            const LabFn &f = input.functions[i];
            callees.clear();
            std::vector<uint32_t> &refs = refers[i];
            for (size_t pc = 0; pc < f.count; ++pc) {
                const LabInst &ins = f.code[pc];
                if (ins.op == OP_SYMBOL) {
                    if (ins.text[0] && *ins.text[0]) {
                        if (auto found = index.find(ins.text[0]); found != index.end()) {
                            refs.push_back(found->second), uses[i].push_back(found->second), symbols[i].push_back(found->second);
                        } else if (data) {
                            // Constant data, such as a lambda that captures nothing, and the functions it holds.
                            if (auto datum = data->find(ins.text[0]); datum != data->end())
                                for (auto &ref : datum->second.refs)
                                    if (auto held = index.find(std::get<1>(ref)); held != index.end())
                                        uses[i].push_back(held->second), symbols[i].push_back(held->second);
                        }
                    }
                    continue;
                }
                // Calls by name: CALL, and GUARD, BYTE_AT and PANIC with their helpers.
                if (ins.op == OP_CALL_PTR || !ins.callee || !ins.callee->name || !*ins.callee->name)
                    continue;
                auto found = index.find(ins.callee->name);
                if (found == index.end()) {
                    sites[ins.callee->name] += 1;
                    continue;
                }
                refs.push_back(found->second);
                uses[i].push_back(found->second);
                if (found->second != i)
                    callees.push_back(found->second);
            }
            llvm::sort(refs);
            refs.erase(std::unique(refs.begin(), refs.end()), refs.end());
            llvm::sort(callees);
            for (size_t k = 0; k < callees.size();) {
                size_t end = k;
                while (end < callees.size() && callees[end] == callees[k])
                    ++end;
                called[i].push_back({callees[k], uint32_t(end - k)});
                k = end;
            }
        }
    };
    size_t size = 0;
    for (size_t i = 0; i < n; ++i)
        size += input.functions[i].count;
    const unsigned workers = size < 100000 ? 1 : threads(SIZE_MAX);
    std::vector<StringMap<double>> sites(workers);
    std::vector<llvm::thread> running;
    for (unsigned w = 1; w < workers; ++w)
        running.emplace_back(thread_stack, scan, n * w / workers, n * (w + 1) / workers, std::ref(sites[w]));
    scan(0, n / workers, sites[0]);
    for (auto &thread : running)
        thread.join();
    out.sites = std::move(sites[0]);
    for (unsigned w = 1; w < workers; ++w)
        for (auto &entry : sites[w])
            out.sites[entry.getKey()] += entry.getValue();
    for (size_t i = 0; i < n; ++i)
        for (auto [callee, count] : called[i])
            callers[callee].push_back({uint32_t(i), count});
    // Which functions refer to each by its address, in module order.
    std::vector<std::vector<uint32_t>> takers(n);
    for (size_t i = 0; i < n; ++i) {
        std::vector<uint32_t> &s = symbols[i];
        llvm::sort(s);
        s.erase(std::unique(s.begin(), s.end()), s.end());
        for (uint32_t j : s)
            if (j != i)
                takers[j].push_back(uint32_t(i));
    }
    std::vector<std::array<uint32_t, 3>> rank;
    std::vector<uint32_t> top;
    std::vector<uint32_t> owner = owners(input, parts, index, callers, takers, rank, top);
    for (size_t i = 0; i < n; ++i) {
        out.own[owner[i]].push_back(uint32_t(i));
        out.weight[owner[i]] += input.functions[i].count;
    }
    layout(out.own, owner, rank, uses);
    // LAB_LLVM_PLAN=FILE writes each function's part, size, group and name there, for the lab.
    if (const char *dump = std::getenv("LAB_LLVM_PLAN")) {
        std::error_code ec;
        raw_fd_ostream file(dump, ec);
        for (size_t p = 0; p < parts && !ec; ++p)
            for (uint32_t i : out.own[p])
                file << p << ' ' << input.functions[i].count << ' ' << input.functions[top[i]].sig.name << ' '
                     << (rank[i][0] == UINT32_MAX ? "-" : input.functions[rank[i][0]].sig.name) << ' ' << input.functions[i].sig.name << '\n';
    }
    // A leaf, a few instructions that call nothing of the program's, such
    // as the check for unwinding after each call, costs less inlined than
    // called, wherever it's called. Each part that calls one gets a copy
    // that it can inline, available_externally, so only its own part writes
    // its code. One that calls the runtime, which a part can see too, has to
    // be smaller: the count changes are just over that, and inlined at each
    // of their tens of thousands of uses they made a large program a quarter
    // slower to write, for no gain measured in it.
    static const double few = setting("LAB_LLVM_LEAF", 16);
    static const double calls = setting("LAB_LLVM_LEAFCALLS", 12);
    static const double share = setting("LAB_LLVM_LEAFGROWTH", 0.1);
    out.copies.resize(parts);
    std::vector<uint32_t> last(n, UINT32_MAX);
    auto copy = [&](uint32_t j) {
        for (auto [caller, calls] : callers[j]) {
            uint32_t p = owner[caller];
            if (p != owner[j] && last[j] != p) {
                // Callers are in module order, so a part can come up again.
                if (out.copies[p].empty() || out.copies[p].back() != j)
                    out.copies[p].push_back(uint32_t(j));
                last[j] = p;
            }
        }
    };
    // A larger one that calls the runtime is copied while what inlining it
    // everywhere would add stays within a share of the program and a fixed
    // allowance, the cheapest first, so a small program has its count
    // changes inlined.
    std::vector<std::pair<double, uint32_t>> larger;
    double total = 0;
    for (size_t j = 0; j < n; ++j) {
        const LabFn &f = input.functions[j];
        total += f.count;
        bool leaf = f.count <= few, outside = false;
        for (size_t pc = 0; leaf && pc < f.count; ++pc)
            switch (f.code[pc].op) {
            case OP_CALL_PTR: leaf = false; break;
            case OP_CALL: case OP_GUARD: case OP_BYTE_AT: case OP_PANIC: {
                const LabSig *callee = f.code[pc].callee;
                leaf = callee && callee->name && *callee->name && index.find(callee->name) == index.end();
                outside = true;
                break;
            }
            default: break;
            }
        if (!leaf)
            continue;
        if (outside && f.count > calls) {
            double sites = 0;
            for (auto [caller, calls] : callers[j])
                sites += calls;
            larger.push_back({sites * f.count, uint32_t(j)});
            continue;
        }
        copy(uint32_t(j));
    }
    llvm::sort(larger);
    double room = total * share + setting("LAB_LLVM_LEAFROOM", 10000);
    for (auto [growth, j] : larger) {
        if (growth > room)
            break;
        room -= growth;
        copy(j);
    }
    for (auto &copies : out.copies) {
        llvm::sort(copies);
        copies.erase(std::unique(copies.begin(), copies.end()), copies.end());
    }
    // What a part calls or takes the address of in another stays visible.
    out.shared.assign(n, false);
    for (size_t p = 0; p < parts; ++p)
        for (const std::vector<uint32_t> *list : {&out.own[p], &out.copies[p]})
            for (uint32_t i : *list)
                for (uint32_t j : refers[i])
                    if (owner[j] != p)
                        out.shared[j] = true;
    return out;
}

// Collects the constant data a plain object (not an archive member) defines,
// where every pointer in it is an absolute one to a global symbol.
void constants(const object::ObjectFile &file, StringMap<Datum> &data) {
    using namespace object;
    auto *elf = dyn_cast<ELFObjectFileBase>(&file);
    if (!elf || file.getArch() != Triple::x86_64 && file.getArch() != Triple::aarch64)
        return;
    const uint64_t absolute = file.getArch() == Triple::x86_64 ? 1 /* R_X86_64_64 */ : 257 /* R_AARCH64_ABS64 */;
    // The relocations of each constant section, by offset; -1 marks one that can't be kept.
    DenseMap<uint64_t, std::vector<std::tuple<uint64_t, std::string, int64_t>>> relocated;
    for (const SectionRef &rela : file.sections()) {
        auto target = rela.getRelocatedSection();
        if (!target) {
            consumeError(target.takeError());
            continue;
        }
        if (*target == file.section_end())
            continue;
        auto &list = relocated[(*target)->getIndex()];
        for (const RelocationRef &r : rela.relocations()) {
            std::string name;
            symbol_iterator to = r.getSymbol();
            bool usable = r.getType() == absolute && to != file.symbol_end();
            if (usable) {
                auto flags = to->getFlags();
                auto named = to->getName();
                usable = flags && named && (*flags & SymbolRef::SF_Global) && !(*flags & SymbolRef::SF_Weak) && !named->empty();
                if (named) name = named->str(); else consumeError(named.takeError());
                if (!flags) consumeError(flags.takeError());
            }
            int64_t addend = 0;
            if (auto a = ELFRelocationRef(r).getAddend()) addend = *a; else consumeError(a.takeError());
            list.push_back({r.getOffset(), usable ? name : std::string(), addend});
        }
        // Whoever goes over a symbol's addresses takes them to be in this order, and nothing in ELF says that they are.
        llvm::sort(list);
    }
    for (const SymbolRef &symbol : file.symbols()) {
        auto flags = symbol.getFlags();
        auto name = symbol.getName();
        auto type = symbol.getType();
        auto section = symbol.getSection();
        auto address = symbol.getValue();
        if (!flags || !name || !type || !section || !address) {
            consumeError(flags.takeError()), consumeError(name.takeError()), consumeError(type.takeError());
            consumeError(section.takeError()), consumeError(address.takeError());
            continue;
        }
        if (!(*flags & SymbolRef::SF_Global) || (*flags & (SymbolRef::SF_Undefined | SymbolRef::SF_Weak | SymbolRef::SF_Common)) ||
            *type != SymbolRef::ST_Data || *section == file.section_end())
            continue;
        auto section_name = (*section)->getName();
        if (!section_name) {
            consumeError(section_name.takeError());
            continue;
        }
        if (!section_name->starts_with(".rodata") && !section_name->starts_with(".data.rel.ro"))
            continue;
        uint64_t size = ELFSymbolRef(symbol).getSize(), at = *address;
        auto contents = (*section)->getContents();
        if (!contents) {
            consumeError(contents.takeError());
            continue;
        }
        if (size == 0 || (*section)->isBSS() || at + size > contents->size())
            continue;
        Datum d;
        d.bytes = contents->substr(at, size).str();
        uint64_t section_align = (*section)->getAlignment().value();
        d.align = std::min<uint64_t>(section_align, at ? (at & -at) : section_align);
        bool kept = true;
        for (auto &[offset, to, addend] : relocated[(*section)->getIndex()]) {
            if (offset + 8 <= at || offset >= at + size)
                continue;
            if (to.empty() || offset < at || offset + 8 > at + size) {
                kept = false;
                break;
            }
            d.refs.push_back({offset - at, to, addend});
        }
        if (kept)
            data[*name] = std::move(d);
    }
}

// Gives each data symbol this module declares that another object defines as
// constant its bytes, as an available_externally constant: LLVM folds what
// the program reads from it, such as an immortal unit's flags and tag, and the
// object the link already has stays the one definition. Done before the part
// is hashed, so a kept object is only used again for the same data.
void fold_constants(Module &module, const StringMap<Datum> &data) {
    LLVMContext &context = module.getContext();
    Type *byte = Type::getInt8Ty(context);
    Type *pointer = PointerType::get(context, 0);
    std::vector<GlobalVariable *> declared;
    for (GlobalVariable &v : module.globals())
        if (v.isDeclaration() && !v.isThreadLocal() && v.hasExternalLinkage() && data.count(v.getName()))
            declared.push_back(&v);
    for (GlobalVariable *old : declared) {
        const Datum &d = data.find(old->getName())->second;
        std::vector<Constant *> fields;
        std::vector<Type *> types;
        uint64_t at = 0;
        auto bytes = [&](uint64_t to) {
            if (to <= at) return;
            auto *chunk = ConstantDataArray::get(context, ArrayRef<uint8_t>((const uint8_t *)d.bytes.data() + at, to - at));
            fields.push_back(chunk), types.push_back(chunk->getType());
            at = to;
        };
        bool usable = true;
        for (auto &[offset, to, addend] : d.refs) {
            bytes(offset);
            GlobalValue *target = module.getNamedValue(to);
            if (!target)
                target = new GlobalVariable(module, byte, false, GlobalValue::ExternalLinkage, nullptr, to);
            if (target == old) {
                usable = false;
                break;
            }
            Constant *ptr = ConstantExpr::getGetElementPtr(byte, target, ConstantInt::get(Type::getInt64Ty(context), addend));
            fields.push_back(ptr), types.push_back(pointer);
            at = offset + 8;
        }
        if (!usable)
            continue;
        bytes(d.bytes.size());
        auto *type = StructType::get(context, types, true);
        auto *made = new GlobalVariable(module, type, true, GlobalValue::AvailableExternallyLinkage, ConstantStruct::get(type, fields));
        made->setAlignment(Align(d.align));
        old->replaceAllUsesWith(made);
        std::string name = old->getName().str();
        old->eraseFromParent();
        made->setName(name);
    }
}

// The symbols the other objects and archives in the link refer to and don't
// define. A function of the program's that none of them or another part
// refers to can be local to its part, which LLVM inlines more readily.
std::string outside(const LabRelease &release, StringSet<> &names, StringMap<Datum> &data) {
    using namespace object;
    // Each file on a thread of its own; what they found is put together in
    // the order of the link, so a later file's data replaces an earlier one's.
    struct Found { StringSet<> names; StringMap<Datum> data; std::string error; };
    std::vector<Found> found(release.other_count);
    auto read = [&](size_t i) {
        Found &out = found[i];
        auto note = [&](const ObjectFile &file) {
            for (const SymbolRef &symbol : file.symbols()) {
                auto flags = symbol.getFlags();
                auto name = symbol.getName();
                if (!flags || !name) {
                    consumeError(flags.takeError()), consumeError(name.takeError());
                    continue;
                }
                if (*flags & SymbolRef::SF_Undefined)
                    out.names.insert(*name);
            }
        };
        auto binary = createBinary(release.others[i]);
        if (!binary) {
            out.error = std::string(release.others[i]) + ": " + toString(binary.takeError());
            return;
        }
        if (auto *file = dyn_cast<ObjectFile>(binary->getBinary())) {
            note(*file);
            if (setting("LAB_LLVM_CONSTANTS", 1) != 0)
                constants(*file, out.data);
        } else if (auto *archive = dyn_cast<Archive>(binary->getBinary())) {
            Error failed = Error::success();
            for (const Archive::Child &child : archive->children(failed)) {
                auto member = child.getAsBinary();
                if (!member) {
                    out.error = std::string(release.others[i]) + ": " + toString(member.takeError());
                    consumeError(std::move(failed));
                    return;
                }
                if (auto *file = dyn_cast<ObjectFile>(member->get()))
                    note(*file);
            }
            if (failed)
                out.error = std::string(release.others[i]) + ": " + toString(std::move(failed));
        } else {
            out.error = std::string(release.others[i]) + ": not an object or archive";
        }
    };
    std::atomic<size_t> next{0};
    auto run = [&] {
        for (size_t i; (i = next++) < release.other_count;)
            read(i);
    };
    std::vector<llvm::thread> workers;
    for (unsigned t = 1; t < threads(release.other_count); ++t)
        workers.emplace_back(thread_stack, run);
    run();
    for (auto &worker : workers)
        worker.join();
    for (Found &f : found) {
        if (!f.error.empty())
            return f.error;
        for (auto &name : f.names)
            names.insert(name.getKey());
        for (auto &entry : f.data)
            data[entry.getKey()] = std::move(entry.getValue());
    }
    return "";
}

// The prepared runtime as bitcode, read once. A part imports the small
// functions of it that it calls, and what they call in turn, as
// available_externally, the way ThinLTO imports: LLVM can inline them, and
// their code is still the runtime object's. Its digest is in each part's key.
struct Runtime {
    std::unique_ptr<MemoryBuffer> bitcode;
    std::string digest;
};

// `v` as a value of type `to`, as the C ABI would pass it, or null.
Value *fit(IRBuilder<> &b, Value *v, Type *to, bool sign) {
    Type *from = v->getType();
    if (from == to)
        return v;
    if (to->isPointerTy() && from->isIntegerTy())
        return b.CreateIntToPtr(b.CreateZExtOrTrunc(v, b.getInt64Ty()), to);
    if (to->isIntegerTy() && from->isPointerTy())
        v = b.CreatePtrToInt(v, b.getInt64Ty()), from = v->getType();
    if (to->isIntegerTy(1) && from->isIntegerTy())
        return b.CreateIsNotNull(v);
    if (to->isIntegerTy() && from->isIntegerTy())
        return sign ? b.CreateSExtOrTrunc(v, to) : b.CreateZExtOrTrunc(v, to);
    if ((to->isDoubleTy() && from->isIntegerTy(64)) || (to->isIntegerTy(64) && from->isDoubleTy()))
        return b.CreateBitCast(v, to);
    return nullptr;
}

// A call the writer typed from the IR, made again with the callee's own type
// and attributes so it can be inlined. False if they differ in more than words.
bool conform(CallInst *call, Function *callee) {
    FunctionType *have = call->getFunctionType(), *want = callee->getFunctionType();
    if (have == want)
        return true;
    if (have->isVarArg() || want->isVarArg() || have->getNumParams() != want->getNumParams())
        return false;
    if (!have->getReturnType()->isVoidTy() && want->getReturnType()->isVoidTy())
        return false;
    IRBuilder<> b(call);
    SmallVector<Value *, 8> args;
    for (unsigned i = 0; i < want->getNumParams(); ++i) {
        Value *arg = fit(b, call->getArgOperand(i), want->getParamType(i), callee->hasParamAttribute(i, Attribute::SExt));
        if (!arg)
            return false;
        args.push_back(arg);
    }
    CallInst *made = b.CreateCall(want, callee, args);
    made->setAttributes(callee->getAttributes());
    made->setCallingConv(callee->getCallingConv());
    if (call->doesNotThrow())
        made->setDoesNotThrow();
    if (!call->use_empty()) {
        Value *back = fit(b, made, have->getReturnType(), callee->hasRetAttribute(Attribute::SExt));
        if (!back) {
            made->eraseFromParent();
            return false;
        }
        call->replaceAllUsesWith(back);
    }
    call->eraseFromParent();
    return true;
}

// Imports what `module` calls of the runtime, up to LAB_LLVM_IMPORT
// instructions, and what that calls, with 0.7 of the room each step. The
// larger functions in `larger` have up to LAB_LLVM_IMPORTMORE. Below 0
// there's nothing to inline: none is imported, not even what's marked
// always_inline, and no leaf is copied from another part.
double import_limit() {
    static const double limit = setting("LAB_LLVM_IMPORT", 30);
    return limit;
}

double import_more() {
    static const double more = setting("LAB_LLVM_IMPORTMORE", 100);
    return more;
}

double import_room() {
    static const double room = setting("LAB_LLVM_IMPORTROOM", 2000);
    return room;
}

// The runtime's functions too large for the usual limit, such as the
// allocator's, that are imported anyway: the cheapest first, while what
// inlining each at all its calls in the program would add stays within a
// fixed allowance. A small program has them inlined; a large one calls them
// from thousands of places, and would be much slower to write for little
// gain.
// The size of each of the runtime's functions that could be imported, read
// from the bitcode once and then kept in the cache under its digest.
std::string runtime_sizes(const Runtime &runtime, const char *cache, StringMap<double> &sizes) {
    std::string kept;
    if (cache && *cache) {
        kept = std::string(cache) + "/runtime-" + runtime.digest + ".sizes";
        SmallVector<char, 0> text;
        if (load(kept, text)) {
            StringRef rest(text.data(), text.size());
            while (!rest.empty()) {
                auto [line, after] = rest.split('\n');
                auto [name, size] = line.split(' ');
                double value = 0;
                if (!name.empty() && !size.getAsDouble(value))
                    sizes[name] = value;
                rest = after;
            }
            return "";
        }
    }
    LLVMContext context;
    auto lazy = getLazyBitcodeModule(runtime.bitcode->getMemBufferRef(), context);
    if (!lazy)
        return toString(lazy.takeError());
    std::unique_ptr<Module> source = std::move(*lazy);
    std::string text;
    for (Function &f : *source) {
        if (f.getLinkage() != GlobalValue::ExternalLinkage || f.isVarArg())
            continue;
        if (Error e = f.materialize())
            return toString(std::move(e));
        if (f.isDeclaration())
            continue;
        sizes[f.getName()] = f.getInstructionCount();
        text += f.getName().str() + " " + std::to_string(f.getInstructionCount()) + "\n";
    }
    if (!kept.empty())
        keep(kept, ArrayRef<char>(text.data(), text.size()));
    return "";
}

std::string choose_larger(const StringMap<double> &sites, const Runtime &runtime, const char *cache, StringSet<> &larger) {
    const double limit = import_limit(), more = import_more();
    if (more <= limit)
        return "";
    StringMap<double> sizes;
    if (std::string problem = runtime_sizes(runtime, cache, sizes); !problem.empty())
        return problem;
    std::vector<std::pair<double, std::string>> candidates;
    for (auto &entry : sites) {
        auto found = sizes.find(entry.getKey());
        if (found == sizes.end())
            continue;
        double size = found->second;
        if (size > limit && size <= more)
            candidates.push_back({entry.getValue() * size, entry.getKey().str()});
    }
    llvm::sort(candidates);
    double room = import_room();
    for (auto &[growth, name] : candidates) {
        if (growth > room)
            break;
        room -= growth;
        larger.insert(name);
    }
    return "";
}

std::string import_runtime(Module &module, const Runtime &runtime, const StringSet<> *larger, size_t &imported) {
    const double limit = import_limit();
    auto lazy = getLazyBitcodeModule(runtime.bitcode->getMemBufferRef(), module.getContext());
    if (!lazy)
        return toString(lazy.takeError());
    std::unique_ptr<Module> source = std::move(*lazy);
    std::vector<std::pair<Function *, double>> work;
    for (Function &f : module)
        if (limit >= 0 && f.isDeclaration() && !f.isIntrinsic())
            if (Function *from = source->getFunction(f.getName()))
                work.push_back({from, larger && larger->contains(f.getName()) ? import_more() : limit});
    DenseMap<Function *, double> seen;
    SetVector<GlobalValue *> chosen;
    while (!work.empty()) {
        auto [f, room] = work.back();
        work.pop_back();
        auto [at, fresh] = seen.try_emplace(f, room);
        if (!fresh && at->second >= room)
            continue;
        at->second = room;
        if (chosen.contains(f) || f->getLinkage() != GlobalValue::ExternalLinkage || f->isVarArg())
            continue;
        if (Error e = f->materialize())
            return toString(std::move(e));
        // A slow path, as the runtime names one, stays out of line,
        // unless the runtime marks it always_inline.
        if (f->isDeclaration() || f->hasFnAttribute(Attribute::NoInline) || f->hasFnAttribute(Attribute::Cold) ||
            (f->getName().ends_with("_slow") && !f->hasFnAttribute(Attribute::AlwaysInline)))
            continue;
        bool plain = true;
        for (const Argument &arg : f->args())
            plain &= !arg.hasByValAttr() && !arg.hasStructRetAttr() && !arg.hasInAllocaAttr() && !arg.hasPreallocatedAttr();
        // What the runtime marks always_inline is imported whatever its size: `sl_alloc`, for one (see RELEASE in rt/core/memory.odin).
        if (!plain || (f->getInstructionCount() > room && !f->hasFnAttribute(Attribute::AlwaysInline)))
            continue;
        chosen.insert(f);
        for (Instruction &ins : instructions(*f))
            if (auto *call = dyn_cast<CallBase>(&ins))
                if (Function *callee = call->getCalledFunction(); callee && !callee->isIntrinsic())
                    work.push_back({callee, room * 0.7});
    }
    imported = chosen.size();
    // What isn't imported is declared as the runtime has it, with its
    // attributes: that sl_panic doesn't return, for one.
    struct Declared { std::string name; FunctionType *type; AttributeList attributes; CallingConv::ID convention; };
    std::vector<Declared> declared;
    for (Function &f : module)
        if (f.isDeclaration() && !f.isIntrinsic())
            if (Function *from = source->getFunction(f.getName()); from && !chosen.contains(from))
                declared.push_back({f.getName().str(), from->getFunctionType(), from->getAttributes(), from->getCallingConv()});
    auto agree = [&](Function *f) {
        SmallVector<CallInst *, 8> calls;
        for (User *user : f->users())
            if (auto *call = dyn_cast<CallInst>(user); call && call->getCalledOperand() == f)
                calls.push_back(call);
        for (CallInst *call : calls)
            conform(call, f);
    };
    for (const Declared &d : declared) {
        Function *old = module.getFunction(d.name);
        Function *made = Function::Create(d.type, GlobalValue::ExternalLinkage, "", module);
        made->setAttributes(d.attributes);
        made->setCallingConv(d.convention);
        old->replaceAllUsesWith(made);
        old->eraseFromParent();
        made->setName(d.name);
        agree(made);
    }
    if (chosen.empty())
        return "";
    if (Error e = source->materializeMetadata())
        return toString(std::move(e));
    std::vector<std::string> names;
    for (GlobalValue *g : chosen) {
        names.push_back(g->getName().str());
        g->setLinkage(GlobalValue::AvailableExternallyLinkage);
    }
    IRMover mover(module);
    if (Error e = mover.move(std::move(source), chosen.getArrayRef(), [](GlobalValue &, IRMover::ValueAdder) {}, true))
        return toString(std::move(e));
    for (const std::string &name : names)
        if (Function *f = module.getFunction(name))
            agree(f);
    return "";
}

struct Part {
    std::string error;
    size_t imported = 0, local = 0;
    size_t own = 0, copied = 0, instructions = 0;
    double built = 0, hashed = 0, optimizing = 0, writing = 0;
    bool hit = false;
};

// How parts are written: optimized for release, or for a debug build, quickly.
struct Mode {
    CodeGenOptLevel level = CodeGenOptLevel::Default;
    std::string pipeline = "O2"; // for lower()
    std::string tag = std::string("\0O2\0", 4); // in the kept object's key
    bool copies = true;  // of leaves from other parts, to inline
    bool verify = true;  // LLVM's verifier
    bool ir_key = false; // key kept objects on lab IR instead of bitcode
    bool align = true;   // start each function at a cache line (align_functions)
    bool unwind = false; // every function has an unwind table and a frame pointer, for a debugger: `-g`'s parts
    bool sections = false; // each function and datum in a section of its own, which the link's --gc-sections leaves out if nothing names it
    std::string sanitizer; // "address" or "thread": see lower_sanitized
};

void hash_sig(BLAKE3 &h, const LabSig &sig) {
    h.update(StringRef(sig.name ? sig.name : ""));
    uint8_t head[2] = {sig.result, sig.count};
    h.update(ArrayRef<uint8_t>(head, 2));
    h.update(ArrayRef<uint8_t>(sig.params, sig.count));
}

// A type of the module's table (lab ABI 10), with all it reaches, as a structure: a type already seen in the part is said by when it was,
// so the key doesn't follow where in the table each is, which types elsewhere in the program change.
void hash_type(BLAKE3 &h, const LabModule &input, uint32_t at, std::vector<uint32_t> &seen, uint32_t &count) {
    if (!at || at > input.type_count || !input.types) {
        h.update(StringRef("none", 5));
        return;
    }
    if (seen[at - 1]) {
        uint32_t back = seen[at - 1];
        h.update(ArrayRef<uint8_t>((const uint8_t *)&back, sizeof back));
        return;
    }
    seen[at - 1] = ++count;
    const LabType &t = input.types[at - 1];
    const uint32_t fixed[4] = {t.size, t.member_count, t.kind, t.shown}; // no padding, whose bytes would be anything
    h.update(StringRef("type", 5));
    h.update(ArrayRef<uint8_t>((const uint8_t *)&fixed, sizeof fixed));
    h.update(StringRef(t.name ? t.name : "", t.name ? std::strlen(t.name) + 1 : 1));
    hash_type(h, input, t.of, seen, count);
    for (uint32_t k = 0; t.members && k < t.member_count; ++k) {
        const LabMember &m = t.members[k];
        h.update(ArrayRef<uint8_t>((const uint8_t *)&m.offset, sizeof m.offset));
        h.update(StringRef(m.name ? m.name : "", m.name ? std::strlen(m.name) + 1 : 1));
        hash_type(h, input, m.type, seen, count);
    }
}

// A part's lab IR as it reaches this writer: everything the object is made from.
void hash_ir(BLAKE3 &h, const LabModule &input, const std::vector<uint32_t> &own) {
    std::vector<uint32_t> seen(input.types ? input.type_count : 0);
    uint32_t types_seen = 0;
    // The file a function is from, and the directory that's from unless it's from the root, as the debug information has both (`DebugLines::file`): without
    // it, the same program in another checkout was given this one's, and a debugger there showed and stopped at the wrong files.
    SmallString<256> dir;
    auto hash_file = [&](StringRef file) {
        h.update(file);
        h.update(StringRef("\0", 1));
        if (file.starts_with("/"))
            return;
        if (dir.empty())
            sys::fs::current_path(dir);
        h.update(StringRef(dir));
        h.update(StringRef("\0", 1));
    };
    for (uint32_t i : own) {
        const LabFn &f = input.functions[i];
        hash_sig(h, f.sig);
        uint64_t count = f.count;
        h.update(ArrayRef<uint8_t>((const uint8_t *)&count, 8));
        for (size_t pc = 0; pc < f.count; ++pc) {
            const LabInst &ins = f.code[pc];
            struct { uint8_t op, kind; uint16_t a, b, target; int64_t value; uint16_t few[12]; } fixed{};
            fixed.op = ins.op, fixed.kind = ins.kind, fixed.a = ins.a, fixed.b = ins.b, fixed.target = ins.target;
            // A literal is read by its symbol's name. Its a is where the
            // compiler had it, which moves when a literal is added before it.
            if (ins.op == OP_LITERAL)
                fixed.a = fixed.b = 0;
            fixed.value = ins.value;
            std::memcpy(fixed.few, ins.few, sizeof fixed.few);
            h.update(ArrayRef<uint8_t>((const uint8_t *)&fixed, sizeof fixed));
            for (const char *t : ins.text) {
                h.update(StringRef(t ? t : ""));
                h.update(StringRef("\0", 1));
            }
            if (ins.callee) {
                hash_sig(h, *ins.callee);
                if (ins.args)
                    h.update(ArrayRef<uint8_t>((const uint8_t *)ins.args, ins.callee->count * sizeof(uint16_t)));
            }
        }
        // Lines only when the compiler gave them, which it does for builds with line tables: without them a part's key
        // is what it was before there were lines, and an edit that only moves code down doesn't write it again.
        // A name without lines, from ABI 10: only in builds that give one (see `begin`).
        if (!f.lines && f.file && f.name) {
            h.update(StringRef("frame", 6));
            hash_file(f.file);
            h.update(StringRef(f.name, std::strlen(f.name) + 1));
        }
        if (f.lines && f.file) {
            h.update(StringRef("lines", 6));
            hash_file(f.file);
            h.update(StringRef(f.name ? f.name : "", f.name ? std::strlen(f.name) + 1 : 1));
            h.update(ArrayRef<uint8_t>((const uint8_t *)f.lines, f.count * sizeof(uint32_t)));
            for (size_t k = 0; f.names && k < f.name_count; ++k) {
                const LabName &n = f.names[k];
                h.update(StringRef(n.name ? n.name : "", n.name ? std::strlen(n.name) + 1 : 1));
                uint32_t fixed[3] = {n.value, n.shown, n.line};
                h.update(ArrayRef<uint8_t>((const uint8_t *)fixed, sizeof fixed));
                // From ABI 10, what it is and the words after its first, only when there are any: names without are keyed as in 9.
                if (n.type || n.more_count || n.local || n.gone_count || n.scope_last) {
                    uint32_t typed[6] = {n.type != 0, n.more_count, n.local, n.gone_count, n.scope_head, n.scope_last};
                    h.update(ArrayRef<uint8_t>((const uint8_t *)typed, sizeof typed));
                    if (n.more)
                        h.update(ArrayRef<uint8_t>((const uint8_t *)n.more, n.more_count * sizeof(uint16_t)));
                    if (n.gone)
                        h.update(ArrayRef<uint8_t>((const uint8_t *)n.gone, n.gone_count * sizeof(uint16_t)));
                    hash_type(h, input, n.type, seen, types_seen);
                }
            }
        }
    }
}

// Whether a function the part owns can be local to it: nothing outside the
// part refers to it, as far as the rest of the link says.
bool local_to_part(const LabModule &input, const Plan &plan, uint32_t i, const StringSet<> *seen) {
    static const bool allowed = setting("LAB_LLVM_LOCAL", 1) != 0;
    const char *name = input.functions[i].sig.name;
    return seen && allowed && !plan.shared[i] && std::strcmp(name, "main") != 0 && !seen->contains(name);
}

// What else a release part's object is made from besides its own lab IR: the
// leaves copied into it, which of its functions are local, the constant data
// of the link it may fold, and what it may import from the runtime. Every
// global the writer names comes from an instruction's text or callee, so
// those are the names whose data and imports can matter.
void hash_release(BLAKE3 &h, const LabModule &input, const Plan &plan, size_t p, const std::vector<uint32_t> &copies,
                  const Runtime *runtime, const StringSet<> *larger, const StringSet<> *seen, const StringMap<Datum> *data) {
    auto mark = [&](const char *what) { h.update(StringRef(what, std::strlen(what) + 1)); };
    mark("copies");
    hash_ir(h, input, copies);
    mark("local");
    std::vector<uint8_t> local;
    for (uint32_t i : plan.own[p])
        local.push_back(local_to_part(input, plan, i, seen));
    h.update(local);
    if (!data && !(runtime && larger))
        return;
    StringSet<> named;
    auto name = [&](const char *text) {
        if (!text || !*text || !named.insert(text).second)
            return;
        if (data)
            if (auto found = data->find(text); found != data->end()) {
                const Datum &d = found->second;
                mark("datum"), mark(text);
                uint64_t head[2] = {d.align, d.bytes.size()};
                h.update(ArrayRef<uint8_t>((const uint8_t *)head, sizeof head));
                h.update(d.bytes);
                for (auto &[offset, to, addend] : d.refs) {
                    int64_t at[2] = {int64_t(offset), addend};
                    h.update(ArrayRef<uint8_t>((const uint8_t *)at, sizeof at));
                    mark(to.c_str());
                }
            }
        if (runtime && larger && larger->contains(text))
            mark("larger"), mark(text);
    };
    for (const std::vector<uint32_t> *list : {&plan.own[p], &copies})
        for (uint32_t i : *list) {
            const LabFn &f = input.functions[i];
            for (size_t pc = 0; pc < f.count; ++pc) {
                const LabInst &ins = f.code[pc];
                for (const char *text : ins.text)
                    name(text);
                if (ins.callee)
                    name(ins.callee->name);
            }
        }
    if (runtime) {
        mark("runtime"), mark(runtime->digest.c_str());
        mark((std::to_string(import_limit()) + " " + std::to_string(import_more())).c_str());
    }
}

// Each of a part's functions starts a cache line, 64 bytes, so where its code falls in lines, and so how fast its loops run, depends
// on its own code alone: not on its name, the order of the part, or how long the code before it is, which any edit elsewhere changes.
// Without it, a rename that moved a loop 16 or 32 bytes made `wide_loop` 18% slower. It makes the code about 6% larger.
// LAB_LLVM_FNALIGN=N starts them at a multiple of N bytes instead; LAB_LLVM_LOOPALIGN=N, if larger, those with a loop once optimized.
void align_functions(Module &module) {
    static const unsigned every = unsigned(setting("LAB_LLVM_FNALIGN", 64)), loops = unsigned(setting("LAB_LLVM_LOOPALIGN", 0));
    SmallVector<std::pair<const BasicBlock *, const BasicBlock *>, 8> edges;
    for (Function &f : module) {
        if (f.isDeclaration() || f.hasAvailableExternallyLinkage())
            continue;
        unsigned want = every;
        if (loops > want) {
            edges.clear();
            FindFunctionBackedges(f, edges);
            if (!edges.empty())
                want = loops;
        }
        if (want > 1)
            f.setAlignment(Align(want));
    }
}

// A sanitized build: what `clang -O1 -fsanitize=address` or `-fsanitize=thread` does to a C file's functions, done to the
// program's. Every function defined here gets the sanitizer's attribute, which is what the pass instruments, keeps its frame
// pointer, as -fno-omit-frame-pointer does (ASan's and TSan's own unwinder follows frame pointers for the stack of a malloc, a
// free or an access), and has unwind tables, which a report's slow unwinder reads. UBSan is no pass of LLVM's: clang writes
// its checks as it writes C, so the program's code gets none, and a package's C, compiled with it, keeps them.
void sanitize_functions(Module &module, StringRef sanitizer) {
    for (Function &f : module) {
        if (f.isDeclaration())
            continue;
        f.addFnAttr(sanitizer == "thread" ? Attribute::SanitizeThread : Attribute::SanitizeAddress);
        f.addFnAttr("frame-pointer", "all");
        f.setUWTableKind(UWTableKind::Async);
    }
}

// The pipeline clang runs at -O1, with the sanitizer's passes last, as clang's addSanitizers puts them (OptimizerLastEP), and
// with the options clang's driver gives them on Linux: ASan doesn't recover, checks use after return when the runtime asks
// (ASAN_OPTIONS=detect_stack_use_after_return), uses ODR indicators, doesn't gather globals in a section a linker could drop
// (that's for Mach-O and COFF, or `-fsanitize-address-globals-dead-stripping`), and registers globals from a constructor in
// each object, which also calls __asan_init and checks the runtime's version (asan.module_ctor). TSan's module pass adds the
// constructor that calls __tsan_init. The objects then link against compiler-rt as a C program's would.
bool lower_sanitized(Module &module, TargetMachine &machine, StringRef sanitizer, raw_pwrite_stream &output,
                     std::string &error, double *optimizing) {
    auto clock = std::chrono::steady_clock::now();
    sanitize_functions(module, sanitizer);
    LoopAnalysisManager loops;
    FunctionAnalysisManager functions;
    CGSCCAnalysisManager scc;
    ModuleAnalysisManager modules;
    PassBuilder builder(&machine);
    builder.registerModuleAnalyses(modules);
    builder.registerCGSCCAnalyses(scc);
    builder.registerFunctionAnalyses(functions);
    builder.registerLoopAnalyses(loops);
    builder.crossRegisterProxies(loops, functions, scc, modules);
    std::string kind = sanitizer.str();
    builder.registerOptimizerLastEPCallback([kind](ModulePassManager &pipeline, OptimizationLevel, ThinOrFullLTOPhase) {
        if (kind == "thread") {
            pipeline.addPass(ModuleThreadSanitizerPass());
            pipeline.addPass(createModuleToFunctionPassAdaptor(ThreadSanitizerPass()));
        } else {
            AddressSanitizerOptions options;
            options.UseAfterScope = true;
            pipeline.addPass(AddressSanitizerPass(options, /*UseGlobalGC=*/false, /*UseOdrIndicator=*/true,
                                                  AsanDtorKind::Global));
        }
    });
    ModulePassManager pipeline = builder.buildPerModuleDefaultPipeline(OptimizationLevel::O1);
    pipeline.run(module, modules);
    if (optimizing)
        *optimizing = since(clock);
    legacy::PassManager passes;
    if (machine.addPassesToEmitFile(passes, output, nullptr, CodeGenFileType::ObjectFile)) {
        error = "object emission not supported";
        return false;
    }
    passes.run(module);
    return true;
}

void write_part(const LabModule &input, const StringSet<> *before, const Plan &plan, size_t p, const char *path, const char *cache,
                const Runtime *runtime, const StringSet<> *larger, const StringSet<> *seen, const StringMap<Datum> *data, Part &out,
                const Mode &mode) {
    auto clock = std::chrono::steady_clock::now();
    // Keyed on lab IR, a kept object is found before any LLVM IR is built.
    std::string kept;
    const std::string &id = identity();
    bool keyed = cache && *cache && !id.empty();
    static const std::vector<uint32_t> none;
    const std::vector<uint32_t> &copies = mode.copies ? plan.copies[p] : none;
    if (keyed && mode.ir_key) {
        BLAKE3 hasher;
        hasher.update(id);
        hasher.update(mode.tag);
        if (std::string name = current_target(); !name.empty())
            hasher.update("|target=" + name);
        hash_ir(hasher, input, plan.own[p]);
        if (setting("LAB_LLVM_PAD", 0) && p == 0)
            hasher.update(StringRef("pad", 4));
        if (mode.copies || runtime || seen || data)
            hash_release(hasher, input, plan, p, copies, runtime, larger, seen, data);
        if (before) // which are marked lab-narrow can't be told from their code then
            for (const auto *some : {&plan.own[p], &copies})
                for (uint32_t i : *some)
                    hasher.update(StringRef(before->contains(input.functions[i].sig.name) ? "narrow" : "word"));
        kept = std::string(cache) + "/" + hex(hasher.final()) + ".o";
        SmallVector<char, 0> object;
        if (load(kept, object)) {
            out.hit = true;
            out.own = plan.own[p].size();
            save(path, object, out.error);
            out.hashed = since(clock);
            return;
        }
        out.hashed = since(clock);
    }
    X86 target(mode.level, mode.sections);
    if (!target.machine) {
        out.error = target.error;
        return;
    }
    Writer writer;
    writer.arm64 = target.triple.isAArch64();
    writer.module.setTargetTriple(TRIPLE_ARG(target.triple));
    writer.module.setDataLayout(target.machine->createDataLayout());
    writer.nounwind = setting("LAB_LLVM_NOUNWIND", 1) != 0;
    writer.unwind = mode.unwind;
    writer.scaled = mode.level != CodeGenOptLevel::None;
    writer.narrowed = mode.level != CodeGenOptLevel::None && mode.sanitizer.empty();
    writer.before = before;
    writer.ours = before && writer.narrowed;
    if (DebugLines::wanted(input, plan.own[p]))
        writer.lines = std::make_unique<DebugLines>(writer.module, input);
    out.own = plan.own[p].size();
    for (uint32_t i : plan.own[p])
        writer.declare(input.functions[i].sig);
    for (uint32_t i : copies)
        writer.declare(input.functions[i].sig);
    if (setting("LAB_LLVM_AGREE", 1) != 0) {
        for (uint32_t i : plan.own[p])
            writer.defined[input.functions[i].sig.name] = &input.functions[i].sig;
        for (uint32_t i : copies)
            writer.defined[input.functions[i].sig.name] = &input.functions[i].sig;
    }
    for (uint32_t i : plan.own[p])
        writer.body(input.functions[i]), out.instructions += input.functions[i].count;
    for (uint32_t i : copies) {
        writer.body(input.functions[i]);
        writer.module.getFunction(input.functions[i].sig.name)->setLinkage(GlobalValue::AvailableExternallyLinkage);
    }
    // With the rest of the link known, what only this part refers to is its own.
    for (uint32_t i : plan.own[p])
        if (local_to_part(input, plan, i, seen))
            writer.module.getFunction(input.functions[i].sig.name)->setLinkage(GlobalValue::InternalLinkage), ++out.local;
    out.copied = copies.size();
    // LAB_LLVM_PAD=N, for the lab: N bytes before the first part's code, as if the program had grown, to show what code that
    // doesn't change owes to where the code before it ends.
    if (static const unsigned pad = unsigned(setting("LAB_LLVM_PAD", 0)); pad && p == 0)
        writer.module.appendModuleInlineAsm(".text\n.skip " + std::to_string(pad) + ", 0xcc");
    if (data)
        fold_constants(writer.module, *data);
    if (writer.lines)
        writer.lines->finish();
    std::string detail;
    raw_string_ostream diagnostics(detail);
    if (mode.verify && verifyModule(writer.module, &diagnostics)) {
        out.error = detail;
        return;
    }
    out.built = since(clock);
    if (const char *dump = std::getenv("LAB_LLVM_DUMP")) {
        std::string name = path;
        std::error_code dumped;
        raw_fd_ostream file(std::string(dump) + "/" + name.substr(name.rfind('/') + 1) + ".bc", dumped);
        if (!dumped)
            WriteBitcodeToFile(writer.module, file);
        since(clock);
    }

    if (keyed && !mode.ir_key) {
        BLAKE3 hasher;
        hasher.update(id);
        hasher.update(mode.tag);
        if (std::string name = current_target(); !name.empty())
            hasher.update("|target=" + name);
        SmallVector<char, 0> bitcode;
        raw_svector_ostream stream(bitcode);
        WriteBitcodeToFile(writer.module, stream);
        // What's imported is chosen after this, by the runtime and the limit.
        if (runtime) {
            hasher.update(runtime->digest), hasher.update(StringRef("\0", 1));
            hasher.update(std::to_string(import_limit()) + " " + std::to_string(import_more()));
            hasher.update(StringRef("\0", 1));
            if (larger)
                for (Function &f : writer.module)
                    if (f.isDeclaration() && larger->contains(f.getName()))
                        hasher.update(f.getName()), hasher.update(StringRef("\0", 1));
        }
        hasher.update(arrayRefFromStringRef(StringRef(bitcode.data(), bitcode.size())));
        kept = std::string(cache) + "/" + hex(hasher.final()) + ".o";
        SmallVector<char, 0> object;
        if (load(kept, object)) {
            out.hit = true;
            if (!save(path, object, out.error))
                return;
            out.hashed = since(clock);
            return;
        }
        out.hashed = since(clock);
    }
    if (runtime) {
        out.error = import_runtime(writer.module, *runtime, larger, out.imported);
        if (!out.error.empty())
            return;
        // And with what it imported, as DIR/<object name>.imported.bc.
        if (const char *dump = std::getenv("LAB_LLVM_DUMP")) {
            std::string name = path;
            std::error_code dumped;
            raw_fd_ostream file(std::string(dump) + "/" + name.substr(name.rfind('/') + 1) + ".imported.bc", dumped);
            if (!dumped)
                WriteBitcodeToFile(writer.module, file);
        }
    }
    SmallVector<char, 0> object;
    raw_svector_ostream stream(object);
    if (!mode.sanitizer.empty() ? !lower_sanitized(writer.module, *target.machine, mode.sanitizer, stream, out.error, &out.optimizing)
                                : !lower(writer.module, *target.machine, mode.pipeline, stream, out.error, &out.optimizing,
                                         mode.align ? function_ref<void(Module &)>(align_functions) : nullptr, path))
        return;
    if (!save(path, object, out.error))
        return;
    if (!kept.empty())
        keep(kept, object);
    out.writing = since(clock);
}

} // namespace

// Writes the module as `count` objects at `paths`, optimized. Which function
// goes in which object depends only on its name and `count`. With `cache`, a
// directory, objects are kept there and used again for the same IR.
static int emit_parts(const LabModule *input, const char *const *paths, size_t count, const char *cache,
                      const LabRelease *release, char *error, size_t capacity, const Mode &mode) {
    auto fail = [&](const std::string &detail) {
        if (error && capacity)
            std::snprintf(error, capacity, "LLVM: %s", detail.c_str());
        return 1;
    };
    if (!input || input->version != 12 || input->inst_size != sizeof(LabInst))
        return fail("incompatible lab ABI");
    if (count == 0)
        return fail("no objects to write");
    llvm_args();
    auto clock = std::chrono::steady_clock::now();
    const auto before = narrow_before(release);
    // The functions in an order of their names, not the order the compiler came to them in, which an edit elsewhere changes: which
    // part each goes in, and what a part holds and in what order, follow it. (Swapping two calls in a large program's `main` wrote 63 parts.)
    std::vector<LabFn> named(input->functions, input->functions + input->count);
    {
        std::vector<std::pair<uint64_t, uint32_t>> keys(named.size());
        for (size_t i = 0; i < named.size(); ++i)
            keys[i] = {name_hash(named[i].sig.name ? named[i].sig.name : ""), uint32_t(i)};
        auto name = [&](uint32_t i) { return StringRef(input->functions[i].sig.name ? input->functions[i].sig.name : ""); };
        std::sort(keys.begin(), keys.end(), [&](const auto &a, const auto &b) {
            return a.first != b.first ? a.first < b.first : name(a.second) < name(b.second);
        });
        for (size_t i = 0; i < named.size(); ++i)
            named[i] = input->functions[keys[i].second];
    }
    LabModule sorted = *input;
    sorted.functions = named.data();
    input = &sorted;
    std::string problem;
    double split = since(clock), reading_ms = 0, larger_ms = 0, outside_ms = 0;
    // What the link's other objects need and hold, first: the plan follows a lambda through its constant data.
    StringSet<> seen;
    StringMap<Datum> data;
    if (release && release->others) {
        problem = outside(*release, seen, data);
        if (!problem.empty())
            return fail(problem);
    }
    outside_ms = since(clock);
    Plan parts = plan(*input, count, release && release->others ? &data : nullptr, problem);
    if (!problem.empty())
        return fail(problem);
    split += since(clock);
    // The runtime's bitcode, kept for the next build of this process.
    static std::mutex reading;
    static std::string read_path;
    static Runtime read;
    const Runtime *runtime = nullptr;
    if (release && release->runtime && *release->runtime) {
        std::lock_guard<std::mutex> hold(reading);
        if (read_path != release->runtime) {
            auto bytes = MemoryBuffer::getFile(release->runtime, false, false);
            if (!bytes)
                return fail(std::string("can't read ") + release->runtime + ": " + bytes.getError().message());
            read.bitcode = std::move(*bytes);
            read.digest = hex(BLAKE3::hash(arrayRefFromStringRef(read.bitcode->getBuffer())));
            read_path = release->runtime;
        }
        runtime = &read;
    }
    reading_ms = since(clock);
    StringSet<> larger;
    if (runtime) {
        if (cache && *cache)
            sys::fs::create_directories(cache);
        problem = choose_larger(parts.sites, *runtime, cache, larger);
        if (!problem.empty())
            return fail(problem);
    }
    larger_ms = since(clock);
    double planned = split + reading_ms + larger_ms + outside_ms;
    if (cache && *cache)
        sys::fs::create_directories(cache);
    // The largest first, so no thread is left with one at the end.
    std::vector<size_t> order(count);
    for (size_t p = 0; p < count; ++p)
        order[p] = p;
    std::stable_sort(order.begin(), order.end(), [&](size_t a, size_t b) { return parts.weight[a] > parts.weight[b]; });
    std::vector<Part> results(count);
    std::atomic<size_t> next{0};
    auto run = [&] {
        for (size_t at; (at = next++) < count;)
            write_part(*input, before.get(), parts, order[at], paths[order[at]], cache, runtime, &larger,
                       release && release->others ? &seen : nullptr, release && release->others ? &data : nullptr, results[order[at]], mode);
    };
    std::vector<llvm::thread> workers;
    for (unsigned t = 1; t < threads(count); ++t)
        workers.emplace_back(thread_stack, run);
    run();
    for (auto &worker : workers)
        worker.join();
    for (size_t p = 0; p < count; ++p)
        if (!results[p].error.empty())
            return fail(results[p].error);
    // It looks at every object there, and only a new one can make them too many. The tests, whose cache has far more, look once a run.
    if (cache && *cache && setting("LAB_LLVM_PRUNE", 1) != 0 && std::any_of(results.begin(), results.end(), [](const Part &r) { return !r.hit; }))
        prune(cache);
    if (timing()) {
        size_t hits = 0;
        for (size_t p = 0; p < count; ++p) {
            const Part &r = results[p];
            hits += r.hit;
            std::fprintf(stderr, "llvm: part %zu own=%zu local=%zu copied=%zu imported=%zu instructions=%zu build_ms=%.0f hash_ms=%.0f opt_ms=%.0f codegen_ms=%.0f%s\n",
                p, r.own, r.local, r.copied, r.imported, r.instructions, r.built, r.hashed, r.optimizing, r.writing, r.hit ? " kept" : "");
        }
        std::fprintf(stderr, "llvm: plan split_ms=%.1f runtime_ms=%.1f larger_ms=%.1f outside_ms=%.1f\n",
            split, reading_ms, larger_ms, outside_ms);
        std::fprintf(stderr, "llvm: %zu parts, %zu kept, plan_ms=%.0f total_ms=%.0f threads=%u\n",
            count, hits, planned, planned + since(clock), threads(count));
    }
    // With LAB_LLVM_ARGS=-time-passes, where code generation went.
    if (TimePassesIsEnabled)
        reportAndResetTimings(&errs());
    return 0;
}

// How release parts are written. Kept objects are found by a hash of the lab
// IR and everything else a part is made from (hash_release), before any LLVM
// IR is built; LAB_LLVM_KEY=bitcode keys them on the module's bitcode instead.
// The lab's settings that change code, or where it goes, in each kept object's key.
static std::string layout_tag() {
    std::string out = "|salt=" + std::to_string(salt());
    for (const char *name : {"LAB_LLVM_RELEASE_PIPELINE", "LAB_LLVM_CODEGEN", "LAB_LLVM_LAYOUT", "LAB_LLVM_FNALIGN", "LAB_LLVM_LOOPALIGN", "LAB_LLVM_PAD", "LAB_LLVM_ARGS", "LAB_LLVM_TAKEN", "LAB_LLVM_LEAD", "LAB_LLVM_SPREAD", "LAB_LLVM_HEAVY"})
        if (const char *text = std::getenv(name))
            out += std::string("|") + name + "=" + text;
    return out;
}

static Mode release_mode() {
    Mode mode;
    mode.pipeline = release_passes();
    mode.level = CodeGenOptLevel(int(setting("LAB_LLVM_CODEGEN", int(mode.level))));
    mode.copies = import_limit() >= 0;
    const char *key = std::getenv("LAB_LLVM_KEY");
    mode.ir_key = !key || std::string(key) != "bitcode";
    if (mode.ir_key) {
        mode.tag += "|ir|";
        mode.tag += setting("LAB_LLVM_NOUNWIND", 1) != 0 ? "nounwind|" : "unwind|";
        mode.tag += setting("LAB_LLVM_AGREE", 1) != 0 ? "agree|" : "|";
    }
    mode.tag += layout_tag();
    // A function no other names goes at the link, as it does from the runtime and from C, rather than staying while its part does: a
    // function only what's folded away reached, as a health route's check runner, or one inlined everywhere it's called.
    mode.sections = true;
    mode.tag += "|sections";
    return mode;
}

extern "C" int lab_emit_release_parts(const LabModule *input, const char *const *paths, size_t count,
                                      const char *cache, char *error, size_t capacity) {
    return emit_parts(input, paths, count, cache, nullptr, error, capacity, release_mode());
}

// A debug build in the same parts, unoptimized: no copies of leaves, LLVM's
// fast instruction selection and register allocation (CodeGenOptLevel::None).
// LAB_LLVM_DEBUG_PIPELINE: none (default) or O0, the passes clang -O0 runs.
// LAB_LLVM_KEY: ir (default), keep objects under a hash of the lab IR, or
// bitcode, under the hash of the module's bitcode as release does.
// LAB_LLVM_VERIFY=0 leaves out LLVM's verifier. LAB_LLVM_ARGS goes to LLVM.
extern "C" int lab_emit_debug_parts(const LabModule *input, const char *const *paths, size_t count,
                                    const char *cache, char *error, size_t capacity) {
    llvm_args();
    Mode mode;
    mode.level = CodeGenOptLevel::None;
    const char *pipeline = std::getenv("LAB_LLVM_DEBUG_PIPELINE");
    mode.pipeline = pipeline && *pipeline ? pipeline : "none";
    if (mode.pipeline != "none" && mode.pipeline != "O0")
        return std::snprintf(error, capacity, "LLVM: unknown LAB_LLVM_DEBUG_PIPELINE"), 1;
    const char *key = std::getenv("LAB_LLVM_KEY");
    mode.ir_key = !key || std::string(key) != "bitcode";
    mode.copies = false;
    mode.align = false;
    mode.unwind = true;
    mode.verify = llvm_verify();
    const char *args = std::getenv("LAB_LLVM_ARGS");
    mode.tag = std::string("\0debug\0", 7) + mode.pipeline + (mode.ir_key ? "|ir|" : "|bc|") + (args ? args : "");
    mode.tag += setting("LAB_LLVM_NOUNWIND", 1) != 0 ? "|nounwind" : "|unwind";
    // write_part reads LAB_LLVM_AGREE in debug parts too.
    mode.tag += setting("LAB_LLVM_AGREE", 1) != 0 ? "|agree" : "|";
    mode.tag += layout_tag();
    mode.tag += "|cfi"; // every function's, from ABI 10
    return emit_parts(input, paths, count, cache, nullptr, error, capacity, mode);
}

extern "C" int lab_emit_release_parts_with(const LabModule *input, const char *const *paths, size_t count,
                                           const char *cache, const LabRelease *release, char *error, size_t capacity) {
    return emit_parts(input, paths, count, cache, release, error, capacity, release_mode());
}

// A `--sanitize` (ASan) or `--tsan` build, in the same parts as a debug build, optimized as clang -O1 is, with the sanitizer's
// passes (lower_sanitized). No copies of leaves and no runtime bitcode: what's inlined from the runtime would be the plain
// runtime's, and the sanitized runtime is prepared objects. Kept objects are keyed on the lab IR and the sanitizer, so a
// sanitized part is never one a plain build kept, nor one of the other sanitizer's.
static int emit_sanitized_parts(const LabModule *input, const char *const *paths, size_t count, const char *cache,
                                char *error, size_t capacity, const char *sanitizer) {
    llvm_args();
    Mode mode;
    mode.level = CodeGenOptLevel::Less;
    mode.pipeline = "O1";
    mode.sanitizer = sanitizer;
    mode.ir_key = true;
    mode.copies = false;
    mode.align = false;
    mode.verify = llvm_verify();
    const char *args = std::getenv("LAB_LLVM_ARGS");
    mode.tag = std::string("\0sanitize\0", 10) + sanitizer + "|O1|ir|" + (args ? args : "");
    mode.tag += setting("LAB_LLVM_NOUNWIND", 1) != 0 ? "|nounwind" : "|unwind";
    mode.tag += setting("LAB_LLVM_AGREE", 1) != 0 ? "|agree" : "|";
    mode.tag += layout_tag();
    return emit_parts(input, paths, count, cache, nullptr, error, capacity, mode);
}

extern "C" int lab_emit_asan_parts(const LabModule *input, const char *const *paths, size_t count,
                                   const char *cache, char *error, size_t capacity) {
    return emit_sanitized_parts(input, paths, count, cache, error, capacity, "address");
}

extern "C" int lab_emit_tsan_parts(const LabModule *input, const char *const *paths, size_t count,
                                   const char *cache, char *error, size_t capacity) {
    return emit_sanitized_parts(input, paths, count, cache, error, capacity, "thread");
}

// What clang made of the runtime, with each name local to it made a hidden
// one, so code inlined into another object can refer to it. The object is
// written from the same bitcode, as clang would at -O2 with sections.
extern "C" int lab_target(const char *triple, char *error, size_t capacity) {
    const std::string name = triple ? triple : "";
    if (!name.empty()) {
        X86 probe(CodeGenOptLevel::None, false, name);
        if (!probe.machine) {
            if (error && capacity)
                std::snprintf(error, capacity, "LLVM: %s", probe.error.c_str());
            return 1;
        }
    }
    std::lock_guard<std::mutex> hold(target_lock);
    target_name = name;
    return 0;
}

extern "C" int lab_prepare_runtime(const char *bitcode, const char *promoted, const char *object,
                                   char *error, size_t capacity) {
    auto fail = [&](const std::string &detail) {
        if (error && capacity)
            std::snprintf(error, capacity, "LLVM: %s", detail.c_str());
        return 1;
    };
    LLVMContext context;
    auto bytes = MemoryBuffer::getFile(bitcode);
    if (!bytes)
        return fail(bytes.getError().message());
    auto parsed = parseBitcodeFile((*bytes)->getMemBufferRef(), context);
    if (!parsed)
        return fail(toString(parsed.takeError()));
    Module &module = **parsed;
    unsigned unnamed = 0;
    for (GlobalValue &g : module.global_values()) {
        if (!g.hasLocalLinkage() || g.getName().starts_with("llvm."))
            continue;
        g.setName(g.hasName() ? (g.getName() + ".sloppy").str() : "sloppy.unnamed." + std::to_string(unnamed++));
        g.setLinkage(GlobalValue::ExternalLinkage);
        g.setVisibility(GlobalValue::HiddenVisibility);
        g.setDSOLocal(true);
        // It was the program's own, and a program is an executable.
        if (auto *v = dyn_cast<GlobalVariable>(&g); v && v->isThreadLocal())
            v->setThreadLocalMode(GlobalValue::LocalExecTLSModel);
    }
    std::string detail;
    raw_string_ostream diagnostics(detail);
    if (verifyModule(module, &diagnostics))
        return fail(detail);
    {
        std::error_code ec;
        raw_fd_ostream out(promoted, ec);
        if (ec)
            return fail(ec.message());
        WriteBitcodeToFile(module, out);
        out.close();
        if (out.has_error())
            return fail(out.error().message());
    }
    // LAB_LLVM_RUNTIME_ALIGN=N starts each of the runtime's functions at a multiple of N bytes.
    if (unsigned align = unsigned(setting("LAB_LLVM_RUNTIME_ALIGN", 0)); align > 1)
        for (Function &f : module)
            if (!f.isDeclaration())
                f.setAlignment(Align(align));
    X86 target(CodeGenOptLevel::Default, true);
    if (!target.machine)
        return fail(target.error);
    std::error_code ec;
    raw_fd_ostream out(object, ec);
    if (ec)
        return fail(ec.message());
    if (!lower(module, *target.machine, "none", out, detail, nullptr))
        return fail(detail);
    out.close();
    if (out.has_error())
        return fail(out.error().message());
    return 0;
}
