/* `ld.lld` in a kit that carries its own linker: lld itself is in llvm.so beside it (lld.cpp), found by this program's run path. */
int sloppy_kit_lld(int argc, const char **argv);

int main(int argc, const char **argv) { return sloppy_kit_lld(argc, argv); }
