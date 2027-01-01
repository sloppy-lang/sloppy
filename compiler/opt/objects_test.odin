#+build !wasi
package opt

import "../rt/abi"

// What objects.odin says of the runtime's structs is how they are.
#assert(offset_of(abi.Object, refs) == OBJECT_COUNT && size_of(abi.Object{}.refs) == 4)
#assert(offset_of(abi.Object, flags) == OBJECT_FLAGS && size_of(abi.Flags) == 2)
#assert(offset_of(abi.Object, size_class) == OBJECT_CLASS && size_of(abi.Object{}.size_class) == 2)
#assert(offset_of(abi.Object, drop) == OBJECT_DROP && size_of(abi.Drop) == 8)
#assert(size_of(abi.Object) == OBJECT_START)
#assert(1 << uint(abi.Flag.Immortal) == OBJECT_IMMORTAL)

#assert(offset_of(abi.String, len) == STRING_LENGTH && size_of(abi.String{}.len) == 8)
#assert(offset_of(abi.String, bytes) == STRING_BYTES && size_of(abi.String{}.bytes) == 8)

#assert(offset_of(abi.Builder, bytes) == BUILDER_TEXT && size_of(abi.Builder{}.bytes) == 8)
#assert(offset_of(abi.Builder, len) == BUILDER_END && size_of(abi.Builder{}.len) == 8)
#assert(offset_of(abi.Builder, cap) == BUILDER_ROOM && size_of(abi.Builder{}.cap) == 8)
#assert(offset_of(abi.Builder, showing) == BUILDER_SHOWING && size_of(abi.Builder{}.showing) == 8)
#assert(offset_of(abi.Builder, small) == BUILDER_SMALL && size_of(abi.Builder{}.small) == BUILDER_SMALL_SIZE)

#assert(abi.SIZE_CLASSES == SIZE_CLASSES && abi.SIZE_STEP == SIZE_STEP)
