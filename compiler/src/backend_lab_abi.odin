package sloppy

import "../opt"

// What a writer is given: kit/lab.h, which says what it all means. The optimizer takes a module and gives one too, so its types are the ones here.
// Only verified modules cross this boundary. Ownership, layout and defer
// obligations have been checked; the writer needs ordinary ABI calls.
LAB_ABI :: opt.LAB_VERSION
Lab_ABI_Kind :: opt.Lab_Kind
Lab_ABI_Opcode :: opt.Lab_Opcode
Lab_ABI_Sig :: opt.Lab_Sig
Lab_ABI_Inst :: opt.Lab_Inst // as big as Lab_Op, so packing can reuse its memory
Lab_ABI_Fn :: opt.Lab_Fn
Lab_ABI_Name :: opt.Lab_Name
Lab_ABI_Type :: opt.Lab_Type
Lab_ABI_Member :: opt.Lab_Member
Lab_ABI_Module :: opt.Lab_Module
Lab_ABI_Release :: opt.Lab_Release

// Only while packing: lab_expand writes these as the operations above.
LAB_NOTHING :: Lab_ABI_Opcode(len(Lab_ABI_Opcode))
LAB_READ_KEPT :: Lab_ABI_Opcode(len(Lab_ABI_Opcode) + 1)
LAB_EXCHANGE :: Lab_ABI_Opcode(len(Lab_ABI_Opcode) + 2)
LAB_INDIRECT :: Lab_ABI_Opcode(len(Lab_ABI_Opcode) + 3)

#assert(LAB_MAX_PARAMS == opt.LAB_MAX_PARAMS)
when LAB_HOST {
	#assert(size_of(Lab_Op) == size_of(Lab_ABI_Inst))
}
