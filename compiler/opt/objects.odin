package opt

// How the runtime has things in memory, as far as a pass goes by it. Where something is, is in bytes from where the thing starts.

// What an object starts with: SlObj in runtime/sloppy.h.
OBJECT_COUNT :: 0 // where its count is, of 4 bytes
OBJECT_FLAGS :: 4 // and its flags, of 2
OBJECT_CLASS :: 6 // and its size class, of 2
OBJECT_DROP :: 8 // and what's called when it goes, or null
OBJECT_START :: 16 // all of that. What's in it comes after, and of a string that's how long it is, in 8 bytes

OBJECT_IMMORTAL :: 2 // of the flags: it's never counted and never freed

// A string: SlString there.
STRING_LENGTH :: OBJECT_START
STRING_BYTES :: 24 // where the address of its text is

// What a text is put together in: SlBuilder there.
BUILDER_TEXT :: 0 // where the address of the text is
BUILDER_END :: 8 // and how long it is, in 8 bytes
BUILDER_ROOM :: 16 // and how much there's room for, in 8 bytes
BUILDER_SHOWING :: 24 // and the address of what's being shown, or null
BUILDER_SMALL :: 32 // the text that it starts with
BUILDER_SMALL_SIZE :: 112

// The runtime has lists of free blocks, one for each size class below SIZE_CLASSES, which is SL_SIZE_CLASSES in runtime/sloppy.c. A class is of blocks of so many
// times 16 bytes.
SIZE_CLASSES :: 16
SIZE_STEP :: 1 << SIZE_SHIFT
SIZE_SHIFT :: 4
