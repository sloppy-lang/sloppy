// Linux x86-64 SysV. Like native.py, write a PIC relocatable object directly.
#include "lab.h"

#include <elf.h>
#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <vector>
#include <sched.h>
#include <unistd.h>

#ifndef SHT_X86_64_UNWIND // musl's elf.h has no name for it
#define SHT_X86_64_UNWIND 0x70000001
#endif

namespace {

// The sections every object has come first. The debugging sections follow when the module has lines, and then
// the symbols and names, whose numbers depend on that (see `Layout`).
enum Section { Null, Text, Rodata, RelaText, EhFrame, RelaEhFrame, Fixed };
enum DebugSection { DebugAbbrev = Fixed, DebugInfo, RelaDebugInfo, DebugLine, RelaDebugLine, AfterDebug };
constexpr unsigned max_instructions_and_params = 32768;
constexpr unsigned page = 4096;
constexpr unsigned arg_regs = 6;
static_assert(sizeof(LabSig) == 48 && sizeof(LabInst) == 72 && sizeof(LabFn) == 104);

int32_t slot(int i) { return -8 * (i + 1); }
constexpr unsigned float_regs = 8;

// Where each parameter travels, as C does it: the next register of its class,
// or the next word in memory.
struct Places {
    struct Place { enum Where : uint8_t { Reg, Xmm, Memory } where; uint8_t index; } at[LAB_MAX_PARAMS];
    unsigned regs = 0, xmms = 0, words = 0;

    explicit Places(const LabSig &sig) {
        for (unsigned i = 0; i < sig.count; ++i) {
            const unsigned kind = sig.params[i];
            if (kind == LAB_F64 && xmms < float_regs) at[i] = {Place::Xmm, uint8_t(xmms++)};
            else if (kind != LAB_F64 && kind != LAB_STACK && regs < arg_regs) at[i] = {Place::Reg, uint8_t(regs++)};
            else at[i] = {Place::Memory, uint8_t(words++)};
        }
    }
    unsigned spills() const { return regs + xmms; }
    // Its home while the function runs: spilled by the entry, or where the caller put it.
    int32_t home(unsigned i) const {
        switch (at[i].where) {
        case Place::Reg: return slot(at[i].index);
        case Place::Xmm: return slot(regs + at[i].index);
        default: return 16 + 8 * int(at[i].index);
        }
    }
};

// Match native.py's inclusive intervals and first-free assignment. Reuse
// heap scratch across functions rather than sizing the host stack for the limit.
struct Frame {
    std::vector<unsigned> last, ends;
    std::vector<int32_t> offsets, rooms;
    std::vector<uint8_t> target;

    // A fallthrough-only consumer can use the result still in rax. Only
    // accept instructions whose first action loads exactly this operand.
    bool forward(const LabFn &f, unsigned i) const {
        if (last[i] != i + 1 || target[i + 1] ||
            f.code[i].op == OP_SLOT || f.code[i].op == OP_PAYLOAD)
            return false;
        const auto &next = f.code[i + 1];
        switch (next.op) {
        case OP_STORE: return next.b == i;
        case OP_SLOT: case OP_RETURN: case OP_READ: return next.a == i;
        case OP_LT: case OP_LE: case OP_GT: case OP_GE: case OP_EQ: case OP_NE:
        case OP_ADD: case OP_SUB: case OP_MUL: case OP_AND: case OP_OR: case OP_XOR:
        case OP_SHL: case OP_SHR: case OP_SAR: case OP_WMUL: case OP_ULT: case OP_ULE:
        case OP_DIV: case OP_UDIV: case OP_REM: case OP_UREM:
            return next.a == i && next.b != i;
        case OP_AT: case OP_EXTEND: return next.a == i;
        default: return false;
        }
    }

    unsigned layout(const LabFn &f, const Places &params) {
        unsigned spills = params.spills();
        unsigned outgoing = 0, room = 0;
        last.resize(f.count);
        target.assign(f.count, 0);
        for (unsigned i = 0; i < f.count; ++i) {
            const LabInst &ins = f.code[i];
            if (ins.target < f.count)
                target[ins.target] = 1;
            last[i] = i;
            auto use = [&](unsigned v) {
                if (v >= i || f.code[v].kind == LAB_VOID)
                    throw std::runtime_error("invalid native operand");
                last[v] = i;
            };
            switch (ins.op) {
            case OP_STORE: case OP_LT: case OP_LE: case OP_GT: case OP_GE:
            case OP_EQ: case OP_NE: case OP_ADD: case OP_SUB: case OP_MUL:
            case OP_WRITE: case OP_OFFSET: case OP_AND: case OP_PAIR:
            case OP_OR: case OP_XOR: case OP_SHL: case OP_SHR: case OP_SAR: case OP_WMUL: case OP_ULT: case OP_ULE:
            case OP_DIV: case OP_UDIV: case OP_REM: case OP_UREM: case OP_FLOAT: case OP_SWAP: case OP_CAS:
                if (ins.op == OP_CAS) use(ins.few[1]);
                use(ins.b);
                [[fallthrough]];
            case OP_SLOT: case OP_LOAD: case OP_WHEN: case OP_UNLESS: case OP_SOME: case OP_READ:
            case OP_AT: case OP_EXTEND: case OP_CONVERT:
                use(ins.a);
                break;
            case OP_RETURN:
                if (f.sig.result != LAB_VOID)
                    use(ins.a);
                break;
            case OP_CALL_PTR:
                use(ins.a);
                [[fallthrough]];
            case OP_CALL: case OP_GUARD: case OP_BYTE_AT: case OP_PANIC:
                if (ins.callee->count > LAB_MAX_PARAMS)
                    throw std::runtime_error("call argument limit exceeded");
                if (ins.callee->count)
                    outgoing = std::max(outgoing, Places(*ins.callee).words);
                for (unsigned j = 0; j < ins.callee->count; ++j)
                    if (ins.callee->params[j] != LAB_ADDR)
                        use(ins.args[j]);
                break;
            case OP_JUMP:
                // Forward uses (including cleanup) span intervening branches.
                // Extend intervals crossing a loop header to every backedge,
                // in source order so overlapping loops see prior extensions.
                if (ins.target < i)
                    for (unsigned v = 0; v < ins.target; ++v)
                        if (last[v] >= ins.target)
                            last[v] = i;
                break;
            }
        }
        offsets.resize(f.count);
        ends.clear();
        for (unsigned i = 0; i < f.count; ++i) {
            // Full-word parameters already have immutable homes: the entry
            // spills, then incoming stack words above saved rbp and return PC.
            if (f.code[i].op == OP_ARG) {
                unsigned a = f.code[i].a;
                if (a >= f.sig.count)
                    throw std::runtime_error("invalid argument index");
                if (f.sig.params[a] != LAB_BOOL) {
                    offsets[i] = params.home(a);
                    continue;
                }
            }
            if (f.code[i].kind == LAB_VOID)
                continue;
            if (forward(f, i)) {
                offsets[i] = 0; // rax, never a stack slot
                continue;
            }
            unsigned s = 0;
            while (s < ends.size() && ends[s] >= i)
                ++s;
            if (s == ends.size())
                ends.push_back(last[i]);
            else
                ends[s] = last[i];
            offsets[i] = slot(spills + s);
        }
        // Room goes below the values. What's kept for it here is the address.
        rooms.assign(f.count, 0);
        for (unsigned i = 0; i < f.count; ++i)
            if (f.code[i].op == OP_ROOM) {
                if (f.code[i].value <= 0 || f.code[i].value > 1 << 20)
                    throw std::runtime_error("invalid room");
                room += unsigned(f.code[i].value + 7) / 8;
                rooms[i] = -8 * int32_t(spills + ends.size() + room);
            }
        // Keep rsp aligned and fixed, with space for the widest call at rsp.
        return ((spills + ends.size() + room + outgoing + 1) / 2) * 16;
    }
};

struct Object {
    std::string text, rodata, names = std::string(1, '\0');
    std::vector<Elf64_Sym> symbols;
    std::unordered_map<std::string_view, uint32_t> indices;
    std::vector<Elf64_Rela> references, places;
    Frame frame;
    struct Jump { size_t pos; unsigned target; };
    std::vector<Jump> jumps;
    std::vector<size_t> positions;

    // What the line table and the unwind table need of each function this object wrote, in order: its rows (an
    // offset in it and a line), where each `leave` is, and whether it has a frame at all. Offsets are from the
    // function's start, so they don't move when the runs are joined.
    struct Row { uint32_t offset, line; };
    struct Written { const char *file, *name; uint32_t rows, rets; bool framed, prologue; };
    std::vector<Written> written;
    std::vector<Row> rows;
    std::vector<uint32_t> rets;
    // Whether the module has lines, and so this object debugging sections; and the first function's symbol,
    // after the null one and the sections' (.rodata, .text, and with lines .debug_abbrev and .debug_line).
    bool debug = false;
    uint32_t first = 3;

    // Neighbouring checks often have the same source line, and overflow
    // messages repeat across functions. Keep the last four misses of each
    // kind, in insertion order, like native.py. The views borrow the input,
    // never rodata, which moves as it grows.
    struct Recent {
        std::string_view value[4]{};
        size_t offset[4]{}, count = 0;
    } recent[2];

    // A part of the module written on a thread of its own (see `emit`). It knows
    // the functions' symbols, and keeps what depends on the order of the whole
    // module for the merge: the names it finds first, the source texts it
    // places, and what it says of a symbol.
    const std::unordered_map<std::string_view, uint32_t> *defined = nullptr;
    static constexpr uint32_t fresh_bit = 0x80000000u;
    std::vector<std::string_view> fresh;
    struct Pending { unsigned kind; std::string_view value; };
    std::vector<Pending> pending;
    struct Said { size_t fn; uint32_t symbol; bool tls; };
    std::vector<Said> said;
    size_t current = 0;
    std::vector<size_t> starts;
    // The runs, when threads wrote the module: their code and relocations are
    // written after this object's own, each moved to where its run starts.
    std::vector<Object> runs;

    void say_tls(uint32_t s) {
        if (!defined) symbols[s].st_info = ELF64_ST_INFO(STB_GLOBAL, STT_TLS);
        else if (said.empty() || said.back().fn != current || said.back().symbol != s) said.push_back({current, s, true});
    }
    void say_weak(uint32_t s) {
        if (defined) { said.push_back({current, s, false}); return; }
        auto &sym = symbols[s];
        if (sym.st_shndx == SHN_UNDEF) sym.st_info = ELF64_ST_INFO(STB_WEAK, STT_NOTYPE);
    }

    size_t address(unsigned kind, std::string_view value) {
        if (defined) {
            pending.push_back({kind, value});
            return 0;
        }
        auto &r = recent[kind];
        for (size_t i = 0; i < 4 && i < r.count; ++i)
            if (r.value[i] == value)
                return r.offset[i];
        size_t i = r.count++ % 4;
        r.value[i] = value;
        r.offset[i] = rodata.size();
        rodata.append(value);
        rodata.push_back('\0');
        return r.offset[i];
    }

    uint32_t name(std::string_view s) {
        uint32_t offset = names.size();
        names.append(s);
        names.push_back('\0');
        return offset;
    }

    uint32_t symbol(std::string_view s) {
        if (defined) {
            if (auto at = defined->find(s); at != defined->end())
                return at->second;
            auto [it, added] = indices.try_emplace(s, fresh_bit | uint32_t(fresh.size()));
            if (added)
                fresh.push_back(s);
            return it->second;
        }
        auto [it, added] = indices.try_emplace(s, symbols.size());
        if (added)
            symbols.push_back({name(s), ELF64_ST_INFO(STB_GLOBAL, STT_NOTYPE), 0, SHN_UNDEF, 0, 0});
        return it->second;
    }

    // The target and host are both little-endian x86-64.
    template<size_t N> void bytes(const char (&s)[N]) { text.append(s, N - 1); }
    void word(int32_t n) { text.append(reinterpret_cast<const char *>(&n), sizeof n); }

    void reference(const char *s, unsigned type) {
        references.push_back({text.size(), ELF64_R_INFO(symbol(s), type), -4});
        word(0); // RIP is relative to the end of the displacement
    }

    // ModR/M for offset(%rbp). Most slots fit a signed one-byte displacement.
    void local(int32_t offset, unsigned reg = 0) {
        const unsigned bits = (reg & 7) << 3;
        if (offset >= -128 && offset <= 127) {
            text.push_back(char(0x45 | bits));
            text.push_back(char(offset));
        } else {
            text.push_back(char(0x85 | bits));
            word(offset);
        }
    }

    // ModR/M for offset(%rax).
    void through_rax(int64_t offset, unsigned reg = 0) {
        if (offset != int32_t(offset))
            throw std::runtime_error("offset too large");
        if (offset >= -128 && offset <= 127) {
            text.push_back(char(0x40 | reg << 3));
            text.push_back(char(offset));
        } else {
            text.push_back(char(0x80 | reg << 3));
            word(int32_t(offset));
        }
    }

    // Integer argument registers: rdi, rsi, rdx, rcx, r8, r9.
    void move_arg(unsigned i, bool save, int32_t offset) {
        static constexpr unsigned regs[] = {7, 6, 2, 1, 8, 9};
        unsigned reg = regs[i];
        text.push_back(reg < 8 ? '\x48' : '\x4c');
        text.push_back(save ? '\x89' : '\x8b');
        local(offset, reg);
    }

    // Its own arguments where they already are, and then constants and
    // addresses: set those and jump, without a frame. False if it's more.
    bool passes_on(const LabFn &f) {
        const unsigned argc = f.sig.count;
        if (argc > arg_regs || f.count < argc + 2 || f.count > argc + arg_regs + 2)
            return false;
        const unsigned at = f.count - 2;
        const LabInst &call = f.code[at], &done = f.code[at + 1];
        if (call.op != OP_CALL || done.op != OP_RETURN)
            return false;
        const LabSig &callee = *call.callee;
        if (callee.count < argc || callee.count > arg_regs || callee.result != f.sig.result ||
            (callee.result != LAB_VOID && callee.result != LAB_I64 && callee.result != LAB_OBJ && callee.result != LAB_STR) ||
            (callee.result != LAB_VOID && done.a != at))
            return false;
        if (call.value)
            return false; // variadic
        const std::string_view target = callee.name;
        if (target.rfind("lab_ref_", 0) == 0 || target.rfind("lab_result_", 0) == 0)
            return false; // written in place, not called
        for (unsigned i = 0; i < argc; ++i)
            if (f.sig.params[i] == LAB_BOOL || f.sig.params[i] >= LAB_F64 || f.code[i].op != OP_ARG || f.code[i].a != i || call.args[i] != i)
                return false;
        for (unsigned i = argc; i < at; ++i)
            if (f.code[i].op != OP_CONST && (f.code[i].op != OP_SYMBOL || f.code[i].value))
                return false;
        for (unsigned j = argc; j < callee.count; ++j)
            if (callee.params[j] >= LAB_ADDR || call.args[j] < argc || call.args[j] >= at)
                return false;
        for (unsigned j = 0; j < argc; ++j)
            if (callee.params[j] >= LAB_ADDR)
                return false;
        static constexpr unsigned regs[] = {7, 6, 2, 1, 8, 9};
        for (unsigned j = argc; j < callee.count; ++j) {
            const LabInst &from = f.code[call.args[j]];
            const unsigned reg = regs[j], low = reg & 7;
            if (from.op == OP_SYMBOL) {
                text.push_back(reg < 8 ? '\x48' : '\x4c'); // mov symbol@GOTPCREL(%rip),reg
                text.push_back('\x8b');
                text.push_back(char(5 | low << 3));
                reference(from.text[0], R_X86_64_REX_GOTPCRELX);
            } else if (from.value == uint32_t(from.value)) {
                if (reg >= 8) text.push_back('\x41');
                text.push_back(char(0xb8 | low)); // mov $n,reg: clears the upper half
                word(int32_t(from.value));
            } else {
                text.push_back(reg < 8 ? '\x48' : '\x49');
                text.push_back(char(0xb8 | low)); // movabs $n,reg
                text.append(reinterpret_cast<const char *>(&from.value), 8);
            }
        }
        bytes("\xe9"); // jmp
        reference(callee.name, R_X86_64_PLT32);
        return true;
    }

    // leave; ret, and where it is, for the unwind table.
    void leave(size_t start) {
        rets.push_back(uint32_t(text.size() - start));
        bytes("\xc9\xc3");
    }

    // movsd between an xmm register and offset(%rbp).
    void move_float(unsigned reg, bool save, int32_t offset, unsigned width = 8) {
        text.push_back(width == 4 ? '\xf3' : '\xf2');
        text.push_back('\x0f');
        text.push_back(save ? '\x11' : '\x10');
        local(offset, reg);
    }

    void function(const LabFn &f) {
        const size_t start = text.size();
        written.push_back({f.file, f.name, uint32_t(rows.size()), uint32_t(rets.size()), false, false});
        uint32_t line = 0;
        if (f.lines)
            for (size_t i = 0; i < f.count && !line; ++i)
                line = f.lines[i];
        if (debug)
            rows.push_back({0, line});
        if (passes_on(f))
            return;
        written.back().framed = true;
        unsigned argc = f.sig.count;
        const Places params(f.sig);
        unsigned size = frame.layout(f, params);
        auto value = [&](int i) { return frame.offsets[i]; };
        auto load = [&](int i) {
            if (value(i)) {
                bytes("\x48\x8b");
                local(value(i));
            }
        };
        auto store = [&](int i) { bytes("\x48\x89"); local(value(i)); };
        bytes("\x55\x48\x89\xe5"); // push rbp; mov rbp,rsp
        while (size >= page) {
            bytes("\x48\x81\xec"); // sub rsp,page
            word(page);
            bytes("\xc6\x04\x24\x00"); // movb $0,(%rsp): probe each page
            size -= page;
        }
        if (size && size <= 127) {
            bytes("\x48\x83\xec");
            text.push_back(char(size));
        } else if (size) {
            bytes("\x48\x81\xec");
            word(size);
        }
        for (unsigned i = 0; i < argc; ++i) {
            const auto &p = params.at[i];
            if (p.where == Places::Place::Reg) move_arg(p.index, true, params.home(i));
            else if (p.where == Places::Place::Xmm) move_float(p.index, true, params.home(i));
        }

        positions.resize(f.count);
        jumps.clear();
        // The body starts here, after the prologue: the first row a debugger stops at.
        if (debug) {
            rows.push_back({uint32_t(text.size() - start), line});
            written.back().prologue = true;
        }
        auto branch = [&](unsigned target) {
            if (target >= f.count)
                throw std::runtime_error("invalid branch target");
            jumps.push_back({text.size(), target});
            word(0);
        };

        for (unsigned i = 0; i < f.count; ++i) {
            positions[i] = text.size();
            if (debug && f.lines && f.lines[i] && f.lines[i] != line) {
                line = f.lines[i];
                if (rows.back().offset == text.size() - start) rows.back().line = line;
                else rows.push_back({uint32_t(text.size() - start), line});
            }
            const LabInst &ins = f.code[i];
            unsigned a = ins.a, b = ins.b;
            switch (ins.op) {
            case OP_LOOP: case OP_DEFER_PUSH:
                continue;
            case OP_ARG:
                if (f.sig.params[a] != LAB_BOOL)
                    continue;
                bytes("\x48\x0f\xb6"); // only the low byte is defined
                local(params.home(a));
                break;
            case OP_CONST:
                if (ins.value >= 0 && ins.value <= UINT32_MAX) {
                    bytes("\xb8"); // mov eax,imm32 zero-extends into rax
                    word(int32_t(ins.value));
                } else {
                    bytes("\x48\xb8"); // movabs
                    text.append(reinterpret_cast<const char *>(&ins.value), sizeof ins.value);
                }
                break;
            case OP_LITERAL:
                bytes("\x48\x8b\x05"); // address of the application's pointer via GOT
                reference(ins.text[0], R_X86_64_GOTPCREL);
                bytes("\x48\x8b\x00"); // mov (%rax),%rax
                break;
            case OP_SLOT: case OP_LOAD:
                load(a);
                break;
            case OP_STORE:
                load(b);
                store(a);
                break;
            case OP_READ: {
                load(a);
                if (ins.few[1] && ins.few[0] < 8) {
                    if (ins.few[0] == 1) bytes("\x48\x0f\xbe");
                    else if (ins.few[0] == 2) bytes("\x48\x0f\xbf");
                    else bytes("\x48\x63");
                    through_rax(ins.value);
                    break;
                }
                switch (ins.few[0]) { // each clears the rest of rax
                case 1: bytes("\x0f\xb6"); break; // movzbl
                case 2: bytes("\x0f\xb7"); break; // movzwl
                case 4: bytes("\x8b"); break;
                case 8: bytes("\x48\x8b"); break;
                default: throw std::runtime_error("invalid read width");
                }
                through_rax(ins.value);
                if (ins.kind == LAB_BOOL && ins.few[0] != 1)
                    throw std::runtime_error("invalid bool width");
                break;
            }
            case OP_WRITE:
                load(a);
                bytes("\x48\x8b"); // mov slot,%rcx
                local(value(b), 1);
                switch (ins.few[0]) {
                case 1: bytes("\x88"); break;
                case 2: bytes("\x66\x89"); break;
                case 4: bytes("\x89"); break;
                case 8: bytes("\x48\x89"); break;
                default: throw std::runtime_error("invalid write width");
                }
                through_rax(ins.value, 1);
                break;
            case OP_OFFSET:
                if (ins.value != int32_t(ins.value))
                    throw std::runtime_error("invalid scale");
                if (ins.value == 1 || ins.value == -1) {
                    load(a);
                    bytes(ins.value == 1 ? "\x48\x03" : "\x48\x2b");
                    local(value(b));
                    break;
                }
                bytes("\x48\x69"); // imul $scale,slot,%rax
                local(value(b));
                word(int32_t(ins.value));
                bytes("\x48\x03"); // add
                local(value(a));
                break;
            case OP_AND: case OP_OR: case OP_XOR: case OP_WMUL:
                load(a);
                if (ins.op == OP_AND) bytes("\x48\x23");
                else if (ins.op == OP_OR) bytes("\x48\x0b");
                else if (ins.op == OP_XOR) bytes("\x48\x33");
                else bytes("\x48\x0f\xaf");
                local(value(b));
                break;
            case OP_SHL: case OP_SHR: case OP_SAR:
                load(a);
                bytes("\x48\x8b"); // mov slot,%rcx
                local(value(b), 1);
                bytes("\x48\xd3");
                text.push_back(ins.op == OP_SHL ? '\xe0' : ins.op == OP_SHR ? '\xe8' : '\xf8');
                break;
            case OP_DIV: case OP_REM: case OP_UDIV: case OP_UREM: {
                const bool sign = ins.op == OP_DIV || ins.op == OP_REM;
                load(a);
                if (sign) bytes("\x48\x99"); // cqto
                else bytes("\x31\xd2"); // xor %edx,%edx
                bytes("\x48\xf7");
                local(value(b), sign ? 7 : 6);
                if (ins.op == OP_REM || ins.op == OP_UREM) bytes("\x48\x89\xd0"); // mov %rdx,%rax
                break;
            }
            case OP_AT:
                if (ins.value != int32_t(ins.value))
                    throw std::runtime_error("offset too large");
                load(a);
                bytes("\x48\x05"); // add $value,%rax
                word(int32_t(ins.value));
                break;
            case OP_EXTEND: {
                const unsigned width = ins.few[0];
                if (width == 1) { if (ins.value) bytes("\x48\x0f\xbe"); else bytes("\x0f\xb6"); }
                else if (width == 2) { if (ins.value) bytes("\x48\x0f\xbf"); else bytes("\x0f\xb7"); }
                else if (width == 4) { if (ins.value) bytes("\x48\x63"); else bytes("\x8b"); }
                else throw std::runtime_error("invalid extension");
                if (value(a)) local(value(a));
                else text.push_back('\xc0'); // from rax itself
                break;
            }
            case OP_FLOAT: {
                const unsigned width = ins.few[0];
                if (ins.value < 4) {
                    static constexpr char ops[] = {'\x58', '\x5c', '\x59', '\x5e'};
                    move_float(0, false, value(a), width);
                    text.push_back(width == 4 ? '\xf3' : '\xf2');
                    text.push_back('\x0f');
                    text.push_back(ops[ins.value]);
                    local(value(b));
                    if (width == 4) bytes("\x66\x0f\x7e\xc0"); // movd %xmm0,%eax
                    else bytes("\x66\x48\x0f\x7e\xc0");
                    break;
                }
                // a < b is b > a, which is false if either isn't a number.
                const bool order = ins.value < 6;
                move_float(0, false, value(order ? b : a), width);
                if (width == 8) text.push_back('\x66');
                bytes("\x0f\x2e"); // ucomis
                local(value(order ? a : b));
                if (ins.value == 4) bytes("\x0f\x97\xc0");      // seta
                else if (ins.value == 5) bytes("\x0f\x93\xc0"); // setae
                else if (ins.value == 6) bytes("\x0f\x94\xc0\x0f\x9b\xc1\x20\xc8"); // sete, setnp, and
                else bytes("\x0f\x95\xc0\x0f\x9a\xc1\x08\xc8"); // setne, setp, or
                bytes("\x0f\xb6\xc0");
                break;
            }
            case OP_CONVERT: {
                const unsigned from = ins.few[0], to = ins.few[1];
                text.push_back((ins.value ? from : to) == 4 ? '\xf3' : '\xf2');
                if (ins.value == 0) bytes("\x48\x0f\x2a"); // cvtsi2s
                else if (ins.value == 2) bytes("\x0f\x5a");
                else if (to == 8) bytes("\x48\x0f\x2c"); // cvtts2si
                else bytes("\x0f\x2c");
                local(value(a));
                if (ins.value == 1) break;
                if (to == 4) bytes("\x66\x0f\x7e\xc0");
                else bytes("\x66\x48\x0f\x7e\xc0");
                break;
            }
            case OP_SWAP: case OP_CAS: {
                const unsigned width = ins.few[0];
                bytes("\x4c\x8b"); // mov slot,%r11
                local(value(a), 3);
                if (ins.op == OP_CAS) {
                    bytes("\x48\x8b"); // mov slot,%rcx
                    local(value(b), 1);
                    load(ins.few[1]);
                } else {
                    load(b);
                }
                if (ins.op == OP_CAS || ins.value) text.push_back('\xf0'); // lock; xchg always is
                if (width == 2) text.push_back('\x66');
                text.push_back(width == 8 ? '\x49' : '\x41');
                if (ins.op == OP_CAS) { text.push_back('\x0f'); text.push_back(width == 1 ? '\xb0' : '\xb1'); text.push_back('\x0b'); }
                else if (ins.value) { text.push_back('\x0f'); text.push_back(width == 1 ? '\xc0' : '\xc1'); text.push_back('\x03'); }
                else { text.push_back(width == 1 ? '\x86' : '\x87'); text.push_back('\x03'); }
                // What it gives is zero-extended. Of 4 bytes an xchg and an xadd see to that, but a cmpxchg that succeeds leaves %rax alone, with
                // whatever was above the value it looked for.
                if (width == 1) bytes("\x0f\xb6\xc0"); // movzbl %al,%eax
                else if (width == 2) bytes("\x0f\xb7\xc0"); // movzwl %ax,%eax
                else if (width == 4 && ins.op == OP_CAS) bytes("\x89\xc0"); // mov %eax,%eax
                break;
            }
            case OP_TRAP:
                bytes("\x0f\x0b");
                continue;
            case OP_SYMBOL:
                if (ins.value == 2) {
                    text.append("\x64\x48\x8b\x04\x25\0\0\0\0\x48\x03\x05", 12); // mov %fs:0,%rax; add x@gottpoff(%rip),%rax
                    say_tls(symbol(ins.text[0]));
                    reference(ins.text[0], R_X86_64_GOTTPOFF);
                    break;
                }
                if (ins.value == 1)
                    say_weak(symbol(ins.text[0]));
                bytes("\x48\x8b\x05"); // its address, from the GOT, unless the linker knows it
                reference(ins.text[0], R_X86_64_REX_GOTPCRELX);
                break;
            case OP_TEXT:
                bytes("\x48\x8d\x05");
                places.push_back({text.size(), ELF64_R_INFO(1, R_X86_64_PC32),
                                  int64_t(address(1, ins.text[0])) - 4});
                word(0);
                break;
            case OP_JUMP:
                bytes("\xe9");
                branch(ins.target);
                break;
            case OP_LT: case OP_LE: case OP_GT: case OP_GE: case OP_EQ: case OP_NE:
            case OP_ULT: case OP_ULE: {
                static constexpr uint8_t cc[] = {0x9c, 0x9e, 0x9f, 0x9d, 0x94, 0x95, 0x92, 0x96};
                const uint8_t holds = cc[ins.op >= OP_ULT ? 6 + (ins.op - OP_ULT) : ins.op - OP_LT];
                load(a);
                bytes("\x48\x3b"); // cmp
                local(value(b));
                bytes("\x0f");
                // A comparison used only by the following branch needn't
                // materialize a boolean. Never fold a separate entry point.
                if (frame.last[i] == i + 1 && !frame.target[i + 1]) {
                    const LabInst &next = f.code[i + 1];
                    if ((next.op == OP_WHEN || next.op == OP_UNLESS) && next.a == i) {
                        uint8_t condition = holds - 0x10; // setcc -> jcc
                        text.push_back(char(condition ^ (next.op == OP_UNLESS)));
                        branch(next.target);
                        ++i;
                        continue;
                    }
                }
                text.push_back(char(holds));
                bytes("\xc0\x48\x0f\xb6\xc0"); // setcc al; movzx rax,al
                break;
            }
            case OP_ADD: case OP_SUB: case OP_MUL:
                load(a);
                if (ins.few[0] == 4) {
                    // Of 32 bits (ABI 12): the operation on eax, which clears what's above, and for one with a sign, extended.
                    const bool sign = ins.few[1];
                    if (ins.op == OP_MUL && !sign) {
                        bytes("\xf7"); // mul slot: edx:eax, with CF if edx isn't 0
                        local(value(b), 4);
                    } else {
                        if (ins.op == OP_ADD) bytes("\x03");
                        if (ins.op == OP_SUB) bytes("\x2b");
                        if (ins.op == OP_MUL) bytes("\x0f\xaf");
                        local(value(b));
                    }
                    bytes("\x0f");
                    text.push_back(sign ? '\x80' : '\x82'); // jo / jb
                    branch(ins.target);
                    if (sign) bytes("\x48\x63\xc0"); // movslq %eax,%rax
                    break;
                }
                if (ins.op == OP_ADD) bytes("\x48\x03");
                if (ins.op == OP_SUB) bytes("\x48\x2b");
                if (ins.op == OP_MUL) bytes("\x48\x0f\xaf");
                local(value(b));
                bytes("\x0f\x80"); // jo
                branch(ins.target);
                break;
            case OP_WHEN: case OP_UNLESS:
                bytes("\x48\x83"); // cmpq $0,slot
                local(value(a), 7);
                bytes("\x00\x0f");
                text.push_back(ins.op == OP_WHEN ? '\x85' : '\x84'); // jne / je
                branch(ins.target);
                break;
            case OP_GUARD: {
                // Whether the call before began a panic, as `lab_unwound` says it in two dozen instructions. A program is an executable
                // with the runtime in it, so the linker knows where the flag is from the thread's pointer.
                const uint32_t flag = symbol("sl_unwinding");
                say_tls(flag);
                bytes("\x64\x80\x3c\x25"); // cmpb $0,%fs:sl_unwinding; jne cleanup
                references.push_back({text.size(), ELF64_R_INFO(flag, R_X86_64_TPOFF32), 0});
                word(0);
                bytes("\x00\x0f\x85");
                branch(ins.target);
                break;
            }
            case OP_CALL: case OP_CALL_PTR: case OP_BYTE_AT: case OP_PANIC: {
                const LabSig &callee = *ins.callee;
                // Reserved physical calls after verification. Get and cast
                // still need the runtime's retain; some transfers ownership.
                if (ins.op == OP_CALL && ins.kind == callee.result && callee.name[0] == 'l') {
                    std::string_view name = callee.name;
                    if (callee.count == 0 && ins.kind == LAB_OBJ && name == "lab_ref_none") {
                        bytes("\x31\xc0"); // xor eax,eax
                        break;
                    }
                    if (callee.count == 1 && callee.params[0] != LAB_ADDR &&
                        f.code[ins.args[0]].kind == callee.params[0]) {
                        unsigned param = callee.params[0];
                        if (ins.kind == LAB_BOOL && param == LAB_OBJ && name == "lab_ref_present") {
                            bytes("\x31\xc0\x48\x83"); // xor eax,eax; cmpq $0,slot
                            local(value(ins.args[0]), 7);
                            bytes("\x00\x0f\x95\xc0"); // setne al
                            break;
                        }
                        if (ins.kind == LAB_OBJ && ((param == LAB_OBJ && name == "lab_ref_some_obj") ||
                                                    (param == LAB_STR && name == "lab_ref_some_str"))) {
                            load(ins.args[0]);
                            break;
                        }
                        if (ins.kind == LAB_BOOL && param == LAB_OBJ &&
                            (name == "lab_result_is_ok" || name == "lab_result_is_err")) {
                            load(ins.args[0]);
                            bytes("\x80\x78\x10"); // cmpb $tag,16(%rax)
                            text.push_back(name == "lab_result_is_ok" ? '\x00' : '\x01');
                            bytes("\x0f\x94\xc0\x0f\xb6\xc0"); // sete al; movzx eax,al
                            break;
                        }
                        if (ins.kind == LAB_I64 && param == LAB_OBJ && name == "lab_result_get_i64") {
                            load(ins.args[0]);
                            bytes("\x48\x8b\x40\x18"); // unaligned-safe mov 24(%rax),%rax
                            break;
                        }
                    }
                }
                const Places to(callee);
                for (unsigned j = 0; j < callee.count; ++j) {
                    if (callee.params[j] != LAB_ADDR) {
                        if (to.at[j].where == Places::Place::Reg) {
                            move_arg(to.at[j].index, false, value(ins.args[j]));
                        } else if (to.at[j].where == Places::Place::Xmm) {
                            move_float(to.at[j].index, false, value(ins.args[j]));
                        } else {
                            load(ins.args[j]);
                            const unsigned at = 8 * to.at[j].index;
                            if (at <= 127) {
                                bytes("\x48\x89\x44\x24"); // mov %rax,disp8(%rsp)
                                text.push_back(char(at));
                            } else {
                                bytes("\x48\x89\x84\x24"); // mov %rax,disp32(%rsp)
                                word(at);
                            }
                        }
                        continue;
                    }
                    if (j >= 2)
                        throw std::runtime_error("invalid address argument");
                    bytes("\x48\x8d"); // lea .rodata+offset(%rip),%rdi or %rsi
                    text.push_back(j == 0 ? '\x3d' : '\x35');
                    places.push_back({text.size(), ELF64_R_INFO(1, R_X86_64_PC32),
                                      int64_t(address(j, ins.text[j])) - 4});
                    word(0);
                }
                if (ins.op == OP_CALL_PTR) {
                    bytes("\x4c\x8b"); // mov slot,%r11
                    local(value(a), 3);
                }
                if (ins.value && (ins.op == OP_CALL || ins.op == OP_CALL_PTR)) {
                    if (ins.value < 1 || ins.value > 1 + int64_t(callee.count))
                        throw std::runtime_error("invalid variadic call");
                    bytes("\xb8"); // how many floats a variadic function is given
                    word(int32_t(to.xmms));
                }
                if (ins.op == OP_CALL_PTR) {
                    bytes("\x41\xff\xd3"); // call *%r11
                } else {
                    bytes("\xe8");
                    reference(callee.name, R_X86_64_PLT32);
                }
                if (ins.op == OP_BYTE_AT) {
                    bytes("\x48\x85\xc0\x0f\x88"); // test rax,rax; js cleanup
                    branch(ins.target);
                } else if (callee.result == LAB_BOOL) {
                    bytes("\x48\x0f\xb6\xc0");
                } else if (callee.result == LAB_F64_I64) {
                    bytes("\x48\x89\xc2\x66\x48\x0f\x7e\xc0"); // mov %rax,%rdx; movq %xmm0,%rax
                } else if (callee.result == LAB_F64 || callee.result == LAB_F64_F64) {
                    bytes("\x66\x48\x0f\x7e\xc0"); // movq %xmm0,%rax
                }
                break;
            }
            case OP_PAYLOAD:
                if (f.code[a].callee->result == LAB_PAIR_F64) {
                    move_float(0, true, value(i));
                    continue;
                }
                if (f.code[a].callee->result == LAB_F64_F64) {
                    move_float(1, true, value(i));
                    continue;
                }
                bytes("\x48\x89"); // spill rdx from the preceding optional call
                local(value(i), 2);
                continue;
            case OP_ROOM:
                bytes("\x48\x8d"); // lea offset(%rbp),%rax
                local(frame.rooms[i]);
                break;
            case OP_PAIR:
                if (f.sig.result == LAB_F64_I64 || f.sig.result == LAB_F64_F64) {
                    move_float(0, false, value(a));
                    if (f.sig.result == LAB_F64_I64) load(b);
                    else move_float(1, false, value(b));
                    leave(start);
                    break;
                }
                load(a);
                if (f.sig.result == LAB_PAIR_F64) {
                    move_float(0, false, value(b));
                } else {
                    bytes("\x48\x8b");
                    local(value(b), 2);
                }
                leave(start);
                break;
            case OP_RETURN: case OP_SOME: case OP_NONE: case OP_UNWIND:
                if (ins.op == OP_RETURN) {
                    if (f.sig.result != LAB_VOID)
                        load(a);
                    if (f.sig.result == LAB_F64)
                        bytes("\x66\x48\x0f\x6e\xc0"); // movq %rax,%xmm0
                } else {
                    bytes("\xb8"); // optional tag in rax, payload in rdx; unwind zeros both
                    word(ins.op == OP_NONE);
                    if (ins.op == OP_SOME) {
                        bytes("\x48\x8b");
                        local(value(a), 2);
                    } else {
                        bytes("\x31\xd2");
                    }
                }
                leave(start);
                break;
            default:
                throw std::runtime_error("unknown native opcode");
            }
            if (ins.kind != LAB_VOID && value(i))
                store(i);
        }
        for (auto [pos, target] : jumps) {
            int32_t delta = int64_t(positions[target]) - int64_t(pos) - 4;
            std::memcpy(text.data() + pos, &delta, sizeof delta);
        }
    }

    void emit(const LabModule &m) {
        // Symbol zero is reserved; symbol one is local to .rodata, two to
        // .text, and with lines three and four to .debug_abbrev and .debug_line.
        // Register all functions before encoding any calls, including forward calls.
        for (size_t i = 0; i < m.count && !debug; ++i)
            debug = m.functions[i].lines && m.functions[i].file;
        first = debug ? 5 : 3;
        symbols.reserve(m.count + 16);
        symbols.resize(first);
        const unsigned sections[] = {Rodata, Text, DebugAbbrev, DebugLine};
        for (uint32_t s = 1; s < first; ++s) {
            symbols[s].st_info = ELF64_ST_INFO(STB_LOCAL, STT_SECTION);
            symbols[s].st_shndx = sections[s - 1];
        }
        indices.reserve(m.count + 16);
        written.reserve(m.count);
        size_t estimate = 0;
        for (size_t i = 0; i < m.count; ++i) {
            const LabFn &f = m.functions[i];
            if (f.sig.count > LAB_MAX_PARAMS || f.count > max_instructions_and_params - f.sig.count)
                throw std::runtime_error(std::string(f.sig.name) + ": argument or frame limit exceeded");
            if (symbol(f.sig.name) != i + first)
                throw std::runtime_error("duplicate function symbol");
            estimate += 64 + f.count * 20;
        }
        const unsigned threads = parts(m);
        if (threads > 1) {
            emit_parts(m, threads, estimate);
            return;
        }
        text.reserve(estimate);
        for (size_t i = 0; i < m.count; ++i) {
            size_t start = text.size();
            function(m.functions[i]);
            define(i, start, text.size() - start);
        }
    }

    void define(size_t i, size_t start, size_t size) {
        auto &sym = symbols[i + first];
        sym.st_info = ELF64_ST_INFO(STB_GLOBAL, STT_FUNC);
        sym.st_shndx = Text;
        sym.st_value = start;
        sym.st_size = size;
    }

    // How many threads write a module: one for a small one, and otherwise one
    // for each CPU this process may run on, up to eight.
    static unsigned parts(const LabModule &m) {
        size_t code = 0;
        for (size_t i = 0; i < m.count; ++i)
            code += m.functions[i].count;
        if (code < 40000 || m.count < 64)
            return 1;
        cpu_set_t cpus;
        unsigned n = sched_getaffinity(0, sizeof cpus, &cpus) == 0 ? unsigned(CPU_COUNT(&cpus)) : 1;
        n = std::min<size_t>({n, 8u, code / 20000});
        return n ? n : 1;
    }

    // Each run of functions is written by a thread into an object of its own,
    // and the runs are joined in order. What a single thread would have made
    // depends on the order of the whole module in three ways, each kept here:
    // a name not defined in the module gets the next symbol where it's first
    // used, a source text is placed in .rodata unless one of the last four
    // placed was the same, and what an instruction says of a symbol takes
    // effect then, before the functions after it are defined.
    void emit_parts(const LabModule &m, unsigned threads, size_t estimate) {
        std::vector<size_t> cut(threads + 1, m.count);
        cut[0] = 0;
        size_t code = 0, done = 0;
        for (size_t i = 0; i < m.count; ++i)
            code += m.functions[i].count + 8;
        for (size_t i = 0, k = 1; i < m.count && k < threads; ++i) {
            done += m.functions[i].count + 8;
            if (done * threads >= code * k)
                cut[k++] = i + 1;
        }
        runs.resize(threads);
        std::vector<std::exception_ptr> failed(threads);
        auto work = [&](unsigned k) {
            Object &o = runs[k];
            o.defined = &indices;
            o.debug = debug;
            try {
                o.text.reserve(estimate / threads + 4096);
                for (size_t i = cut[k]; i < cut[k + 1]; ++i) {
                    o.current = i;
                    o.starts.push_back(o.text.size());
                    o.function(m.functions[i]);
                }
                o.starts.push_back(o.text.size());
            } catch (...) {
                failed[k] = std::current_exception();
            }
        };
        std::vector<std::thread> workers;
        for (unsigned k = 1; k < threads; ++k)
            workers.emplace_back(work, k);
        work(0);
        for (auto &w : workers)
            w.join();
        for (auto &e : failed)
            if (e)
                std::rethrow_exception(e);
        size_t base = text.size();
        for (unsigned k = 0; k < threads; ++k) {
            Object &o = runs[k];
            std::vector<uint32_t> named(o.fresh.size());
            for (size_t j = 0; j < o.fresh.size(); ++j)
                named[j] = symbol(o.fresh[j]);
            auto global = [&](uint32_t s) { return s & fresh_bit ? named[s & ~fresh_bit] : s; };
            size_t s = 0;
            for (size_t i = cut[k]; i < cut[k + 1]; ++i) {
                for (; s < o.said.size() && o.said[s].fn == i; ++s) {
                    if (o.said[s].tls) say_tls(global(o.said[s].symbol));
                    else say_weak(global(o.said[s].symbol));
                }
                define(i, base + o.starts[i - cut[k]], o.starts[i - cut[k] + 1] - o.starts[i - cut[k]]);
            }
            for (auto &r : o.references) {
                r.r_offset += base;
                r.r_info = ELF64_R_INFO(global(ELF64_R_SYM(r.r_info)), ELF64_R_TYPE(r.r_info));
            }
            if (o.places.size() != o.pending.size())
                throw std::runtime_error("native writer: unmatched source text");
            for (size_t j = 0; j < o.places.size(); ++j) {
                auto &r = o.places[j];
                r.r_offset += base;
                r.r_addend = int64_t(address(o.pending[j].kind, o.pending[j].value)) - 4;
            }
            base += o.text.size();
        }
    }

    // Unsigned and signed LEB128, as DWARF writes numbers.
    static void uleb(std::string &out, uint64_t v) {
        do {
            uint8_t b = v & 0x7f;
            v >>= 7;
            out.push_back(char(v ? b | 0x80 : b));
        } while (v);
    }
    static void sleb(std::string &out, int64_t v) {
        for (bool more = true; more;) {
            uint8_t b = v & 0x7f;
            v >>= 7;
            more = !((v == 0 && !(b & 0x40)) || (v == -1 && (b & 0x40)));
            out.push_back(char(more ? b | 0x80 : b));
        }
    }
    template<typename T> static void put(std::string &out, T v) { out.append(reinterpret_cast<const char *>(&v), sizeof v); }
    template<typename T> static void patch(std::string &out, size_t at, T v) { std::memcpy(out.data() + at, &v, sizeof v); }

    // What the unwind and line tables are made of, once the functions are where they'll be in .text.
    struct Tables {
        std::string eh, abbrev, info, line;
        std::vector<Elf64_Rela> eh_relocs, info_relocs, line_relocs;
    };

    // Each function in module order, with where it starts and how long it is, its rows and its returns.
    template<typename F> void each_written(F &&visit) const {
        size_t i = 0;
        auto walk = [&](const Object &o) {
            for (size_t j = 0; j < o.written.size(); ++j, ++i) {
                const Written &w = o.written[j];
                const bool last = j + 1 == o.written.size();
                const uint32_t rows_end = last ? uint32_t(o.rows.size()) : o.written[j + 1].rows;
                const uint32_t rets_end = last ? uint32_t(o.rets.size()) : o.written[j + 1].rets;
                const Elf64_Sym &sym = symbols[i + first];
                visit(w, sym.st_value, sym.st_size, o.rows.data() + w.rows, o.rows.data() + rows_end,
                      o.rets.data() + w.rets, o.rets.data() + rets_end);
            }
        };
        if (runs.empty()) walk(*this);
        for (auto &o : runs) walk(o);
    }

    // .eh_frame: a CIE for what every function starts as (the return address at the CFA, which is rsp + 8), and FDEs that each cover
    // a run of functions one after another. One with a frame pushes rbp and moves rsp into it, and from then on the CFA is rbp + 16,
    // except between a `leave` and its `ret`. One that only passes a call on never moves rsp. Where the next function starts, the CFA
    // is rsp + 8 again and rbp is as it was in the caller (DW_CFA_restore), as at the start of an FDE of its own.
    //
    // An FDE for each function costs the linker most of what the table costs it (it reads each FDE and its relocation, and sorts them
    // for .eh_frame_hdr), so a run shares one. An unwinder finds the run's FDE by the address and reads its instructions up to it, so a
    // run's instructions are kept short (RUN_BYTES), which bounds that read.
    static constexpr size_t RUN_BYTES = 1024;
    void unwind_table(Tables &t, size_t code) const {
        (void)code;
        // Written through a pointer into room for the most it can take, as appending to a string a few bytes at a time costs more than
        // the table: for a function, 5 to advance, 4 to start, 8 for its frame, 12 for each return and 24 for the header and padding of a
        // run it may start.
        std::string &eh = t.eh;
        size_t functions = written.size(), returns = rets.size();
        for (auto &o : runs) {
            functions += o.written.size();
            returns += o.rets.size();
        }
        size_t most = 32 + functions * (5 + 4 + 8 + 24) + returns * 12;
        eh.resize(most);
        char *const base = eh.data();
        char *p = base;
        auto bytes = [&](const char *b, size_t n) { std::memcpy(p, b, n); p += n; };
        auto u32 = [&](uint32_t v) { std::memcpy(p, &v, 4); p += 4; };
        auto pad = [&](char *start) {
            while ((p - start) % 8) *p++ = 0; // DW_CFA_nop
            uint32_t length = uint32_t(p - start - 4);
            std::memcpy(start, &length, 4);
        };
        // The CIE: version 1, "zR", code alignment 1, data alignment -8, the return address in column 16, pc-relative signed 4-byte
        // addresses, then DW_CFA_def_cfa rsp, 8 and DW_CFA_offset rip, cfa - 8.
        u32(0);
        u32(0);
        bytes("\x01zR\x00\x01\x78\x10\x01\x1b\x0c\x07\x08\x90\x01", 14);
        pad(base);
        auto advance = [&](uint32_t delta) {
            if (delta == 0) return;
            if (delta < 64) *p++ = char(0x40 | delta);
            else if (delta < 256) { *p++ = 0x02; *p++ = char(delta); }
            else if (delta < 65536) { *p++ = 0x03; uint16_t d = uint16_t(delta); std::memcpy(p, &d, 2); p += 2; }
            else { *p++ = 0x04; u32(delta); }
        };
        char *at = nullptr; // the open FDE
        size_t begin = 0, end = 0, now = 0; // where its functions start and end, and where its rows are up to
        auto close = [&]() {
            if (!at) return;
            uint32_t reach = uint32_t(end - begin);
            std::memcpy(at + 12, &reach, 4);
            pad(at);
            at = nullptr;
        };
        each_written([&](const Written &w, size_t start, size_t size, const Row *, const Row *, const uint32_t *ret, const uint32_t *rets_end) {
            if (at && size_t(p - at) > RUN_BYTES) close();
            if (!at) {
                at = p;
                u32(0);
                u32(uint32_t(at - base + 4)); // back to the CIE
                t.eh_relocs.push_back({size_t(p - base), ELF64_R_INFO(2, R_X86_64_PC32), int64_t(start)});
                u32(0);
                u32(0); // how far it reaches, when it's closed
                *p++ = 0; // no augmentation data
                begin = now = start;
            } else {
                advance(uint32_t(start - now));
                bytes("\x0c\x07\x08\xc6", 4); // the CFA is rsp + 8, and rbp the caller's
                now = start;
            }
            end = start + size;
            if (!w.framed) return;
            bytes("\x41\x0e\x10\x86\x02\x43\x0d\x06", 8); // push rbp; mov rbp, rsp
            now = start + 4;
            for (; ret != rets_end; ++ret) {
                advance(uint32_t(start + *ret + 1 - now));
                bytes("\x0c\x07\x08", 3); // after leave: rsp + 8
                now = start + *ret + 1;
                if (*ret + 2 < size) {
                    *p++ = 0x41;
                    bytes("\x0c\x06\x10", 3); // after ret, the code that follows has the frame
                    now = start + *ret + 2;
                }
            }
        });
        close();
        eh.resize(size_t(p - base));
    }

    // .debug_line, and the compile unit in .debug_info that points at it, as DWARF 4. The unit covers all of .text,
    // one sequence of rows from the functions' own: a row where each starts, one where its body starts after the
    // prologue, and one wherever an instruction's line changes. A function without lines has line 0, which is none,
    // and a debugger steps over it. One with a name has a subprogram, so a backtrace says what the source calls it.
    void line_table(Tables &t, size_t code) const {
        std::unordered_map<std::string_view, uint32_t> numbers;
        std::vector<std::string_view> files;
        each_written([&](const Written &w, size_t, size_t, const Row *, const Row *, const uint32_t *, const uint32_t *) {
            if (w.file && numbers.try_emplace(w.file, uint32_t(files.size() + 1)).second)
                files.push_back(w.file);
        });
        std::string &l = t.line;
        put(l, uint32_t(0)); // length
        put(l, uint16_t(4));
        put(l, uint32_t(0)); // the header's length
        const size_t header = l.size();
        l.append("\x01\x01\x01\xfb\x0e\x0d", 6); // minimum instruction length, operations per one, is_stmt, line base -5, range 14, opcode base 13
        l.append("\x00\x01\x01\x01\x01\x00\x00\x00\x01\x00\x00\x01", 12); // the standard opcodes' operands
        l.push_back(0); // no directories: a file's name is as the compiler gave it, from comp_dir
        for (auto f : files) {
            l.append(f);
            l.push_back(0);
            l.append("\0\0\0", 3); // directory, time and length
        }
        l.push_back(0);
        patch(l, header - 4, uint32_t(l.size() - header));
        l.append("\x00\x09\x02", 3); // DW_LNE_set_address .text
        t.line_relocs.push_back({l.size(), ELF64_R_INFO(2, R_X86_64_64), 0});
        put(l, uint64_t(0));
        uint64_t address = 0;
        int64_t line = 1;
        uint32_t file = 1;
        auto row = [&](uint64_t to, int64_t at) {
            int64_t step = at - line;
            uint64_t by = to - address;
            if (step < -5 || step > 8) {
                l.push_back(3); // DW_LNS_advance_line
                sleb(l, step);
                step = 0;
            }
            if ((step + 5) + 14 * by + 13 > 255) {
                l.push_back(2); // DW_LNS_advance_pc
                uleb(l, by);
                by = 0;
            }
            l.push_back(char((step + 5) + 14 * by + 13));
            address = to, line = at;
        };
        each_written([&](const Written &w, size_t start, size_t, const Row *r, const Row *end, const uint32_t *, const uint32_t *) {
            if (w.file && numbers[w.file] != file) {
                file = numbers[w.file];
                l.push_back(4); // DW_LNS_set_file
                uleb(l, file);
            }
            for (const Row *first = r; r != end; ++r) {
                if (w.prologue && r == first + 1)
                    l.push_back(10); // DW_LNS_set_prologue_end
                row(start + r->offset, w.file ? r->line : 0);
            }
        });
        l.push_back(2);
        uleb(l, code - address);
        l.append("\x00\x01\x01", 3); // DW_LNE_end_sequence
        patch(l, 0, uint32_t(l.size() - 4));

        // DW_TAG_compile_unit: producer, language, name, stmt_list, comp_dir, low_pc, high_pc; its children each a
        // DW_TAG_subprogram: name, low_pc, high_pc as a length.
        t.abbrev.append("\x01\x11\x01" "\x25\x08" "\x13\x05" "\x03\x08" "\x10\x17" "\x1b\x08" "\x11\x01" "\x12\x07" "\x00\x00"
                        "\x02\x2e\x00" "\x03\x08" "\x11\x01" "\x12\x06" "\x00\x00" "\x00", 31);
        std::string &d = t.info;
        put(d, uint32_t(0));
        put(d, uint16_t(4));
        t.info_relocs.push_back({d.size(), ELF64_R_INFO(3, R_X86_64_32), 0});
        put(d, uint32_t(0));
        d.push_back(8);
        d.push_back(1);
        d.append("sloppy native writer");
        d.push_back(0);
        put(d, uint16_t(0x0c)); // DW_LANG_C99: what a debugger reads expressions as
        if (!files.empty()) d.append(files[0]);
        d.push_back(0);
        t.info_relocs.push_back({d.size(), ELF64_R_INFO(4, R_X86_64_32), 0});
        put(d, uint32_t(0));
        char cwd[4096];
        if (getcwd(cwd, sizeof cwd)) d.append(cwd);
        d.push_back(0);
        t.info_relocs.push_back({d.size(), ELF64_R_INFO(2, R_X86_64_64), 0});
        put(d, uint64_t(0));
        put(d, uint64_t(code));
        each_written([&](const Written &w, size_t start, size_t size, const Row *, const Row *, const uint32_t *, const uint32_t *) {
            if (!w.name || !w.file)
                return;
            d.push_back(2);
            d.append(w.name);
            d.push_back(0);
            t.info_relocs.push_back({d.size(), ELF64_R_INFO(2, R_X86_64_64), int64_t(start)});
            put(d, uint64_t(0));
            put(d, uint32_t(size));
        });
        d.push_back(0);
        patch(d, 0, uint32_t(d.size() - 4));
    }

    void write(const char *path) {
        size_t code = text.size(), relocations = references.size() + places.size();
        for (auto &o : runs) {
            code += o.text.size();
            relocations += o.references.size() + o.places.size();
        }
        Tables tables;
        unwind_table(tables, code);
        if (debug)
            line_table(tables, code);
        const unsigned count = (debug ? unsigned(AfterDebug) : unsigned(Fixed)) + 3, symtab = count - 3, stack = count - 2, strtab = count - 1;

        Elf64_Ehdr h{};
        std::memcpy(h.e_ident, ELFMAG, SELFMAG);
        h.e_ident[EI_CLASS] = ELFCLASS64;
        h.e_ident[EI_DATA] = ELFDATA2LSB;
        h.e_ident[EI_VERSION] = h.e_version = EV_CURRENT;
        h.e_type = ET_REL;
        h.e_machine = EM_X86_64;
        h.e_ehsize = h.e_shoff = sizeof h;
        h.e_shentsize = sizeof(Elf64_Shdr);
        h.e_shnum = count;
        h.e_shstrndx = strtab;

        std::vector<Elf64_Shdr> sections(count);
        // What each section holds, as pieces written one after another.
        struct Piece { const void *bytes; size_t size; };
        std::vector<std::vector<Piece>> pieces(count);
        size_t offset = sizeof h + count * sizeof(Elf64_Shdr);
        auto section = [&](unsigned id, const char *label, unsigned type, unsigned flags,
                           size_t size, unsigned link = 0, unsigned info = 0, size_t entry = 0) {
            sections[id] = {name(label), type, flags, 0, offset, size, link, info, 8, entry};
            offset += (size + 7) & ~size_t(7);
        };
        auto rela = [](const std::vector<Elf64_Rela> &r) { return Piece{r.data(), r.size() * sizeof(Elf64_Rela)}; };
        section(Text, ".text", SHT_PROGBITS, SHF_ALLOC | SHF_EXECINSTR, code);
        pieces[Text].push_back({text.data(), text.size()});
        for (auto &o : runs) pieces[Text].push_back({o.text.data(), o.text.size()});
        section(Rodata, ".rodata", SHT_PROGBITS, SHF_ALLOC, rodata.size());
        pieces[Rodata].push_back({rodata.data(), rodata.size()});
        section(RelaText, ".rela.text", SHT_RELA, SHF_INFO_LINK, relocations * sizeof(Elf64_Rela),
                symtab, Text, sizeof(Elf64_Rela));
        // The replay order is calls first, then source locations, each run's after this object's own.
        pieces[RelaText].push_back(rela(references));
        for (auto &o : runs) pieces[RelaText].push_back(rela(o.references));
        pieces[RelaText].push_back(rela(places));
        for (auto &o : runs) pieces[RelaText].push_back(rela(o.places));
        section(EhFrame, ".eh_frame", SHT_X86_64_UNWIND, SHF_ALLOC, tables.eh.size());
        pieces[EhFrame].push_back({tables.eh.data(), tables.eh.size()});
        section(RelaEhFrame, ".rela.eh_frame", SHT_RELA, SHF_INFO_LINK, tables.eh_relocs.size() * sizeof(Elf64_Rela),
                symtab, EhFrame, sizeof(Elf64_Rela));
        pieces[RelaEhFrame].push_back(rela(tables.eh_relocs));
        if (debug) {
            section(DebugAbbrev, ".debug_abbrev", SHT_PROGBITS, 0, tables.abbrev.size());
            pieces[DebugAbbrev].push_back({tables.abbrev.data(), tables.abbrev.size()});
            section(DebugInfo, ".debug_info", SHT_PROGBITS, 0, tables.info.size());
            pieces[DebugInfo].push_back({tables.info.data(), tables.info.size()});
            section(RelaDebugInfo, ".rela.debug_info", SHT_RELA, SHF_INFO_LINK, tables.info_relocs.size() * sizeof(Elf64_Rela),
                    symtab, DebugInfo, sizeof(Elf64_Rela));
            pieces[RelaDebugInfo].push_back(rela(tables.info_relocs));
            section(DebugLine, ".debug_line", SHT_PROGBITS, 0, tables.line.size());
            pieces[DebugLine].push_back({tables.line.data(), tables.line.size()});
            section(RelaDebugLine, ".rela.debug_line", SHT_RELA, SHF_INFO_LINK, tables.line_relocs.size() * sizeof(Elf64_Rela),
                    symtab, DebugLine, sizeof(Elf64_Rela));
            pieces[RelaDebugLine].push_back(rela(tables.line_relocs));
            for (unsigned id : {DebugAbbrev, DebugInfo, DebugLine})
                sections[id].sh_addralign = 1;
        }
        section(symtab, ".symtab", SHT_SYMTAB, 0, symbols.size() * sizeof(Elf64_Sym),
                strtab, first, sizeof(Elf64_Sym));
        pieces[symtab].push_back({symbols.data(), symbols.size() * sizeof(Elf64_Sym)});
        section(stack, ".note.GNU-stack", SHT_PROGBITS, 0, 0);
        section(strtab, ".strtab", SHT_STRTAB, 0, 0);
        sections[strtab].sh_size = names.size(); // includes its own name
        pieces[strtab].push_back({names.data(), names.size()});

        FILE *out = std::fopen(path, "wb");
        if (!out)
            throw std::runtime_error(std::strerror(errno));
        bool ok = std::fwrite(&h, sizeof h, 1, out) && std::fwrite(sections.data(), sizeof(Elf64_Shdr), count, out) == count;
        uint64_t zero = 0;
        for (unsigned i = Text; ok && i < count; ++i) {
            for (auto &p : pieces[i])
                if (ok && p.size)
                    ok = std::fwrite(p.bytes, 1, p.size, out) == p.size;
            size_t pad = i == strtab ? 0 : (-sections[i].sh_size & 7);
            if (ok && pad)
                ok = std::fwrite(&zero, 1, pad, out) == pad;
        }
        if (std::fclose(out) || !ok)
            throw std::runtime_error("failed writing native object");
    }
};

} // namespace

extern "C" int lab_emit(const LabModule *module, const char *path, char *error, size_t capacity) {
    try {
        if (!module || module->version != 12 || module->inst_size != sizeof(LabInst))
            throw std::runtime_error("native writer: incompatible LabModule ABI");
        Object obj;
        obj.emit(*module);
        obj.write(path);
        return 0;
    } catch (const std::exception &e) {
        if (error && capacity)
            std::snprintf(error, capacity, "%s", e.what());
        return 1;
    }
}
