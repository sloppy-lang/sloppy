package opt

// The names of those that have an operation on a number narrower than a word, as `narrow` in kit/llvm.cpp tells one. Once the optimizer has gone over a module
// any function can have them, and LabRelease in kit/lab.h says what a writer does with the names of those that had them before.
narrow_functions :: proc(functions: []Lab_Fn) -> []cstring {
	narrow :: proc(ins: ^Lab_Inst) -> bool {
		bytes := ins.few[0]
		#partial switch ins.op {
		case .Offset: return ins.kind == .I64 && (bytes == 1 || bytes == 2 || bytes == 4)
		case .Wmul, .And, .Or, .Xor, .Shl, .Shr, .Sar, .Div, .Rem: return bytes == 1 || bytes == 2 || bytes == 4
		case .Add, .Sub, .Mul: return bytes == 4
		}
		return false
	}
	names := make([dynamic]cstring)
	for &f in functions do for &ins in f.code do if narrow(&ins) {
		append(&names, f.sig.name)
		break
	}
	return names[:]
}
