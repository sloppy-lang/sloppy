/* `clang` in a kit that carries its own: clang itself is in llvm.so (clang.cpp), found by this program's run path. */
int sloppy_kit_clang(int argc, const char **argv);

int main(int argc, const char **argv) { return sloppy_kit_clang(argc, argv); }
