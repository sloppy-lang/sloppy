#!/usr/bin/env bash
# sqlite-driver.sh: the SQLite driver as one C file, for a program written as LLVM IR to link (objects.sh) and for its table of what C takes
# (c-sigs.sh). C has it in the program itself, from headers where everything is `static`; here their functions are given names, as
# kit/prepare.py does for the native driver and lab_drivers_source for a native build's.
set -euo pipefail
runtime="$(dirname "$0")/../compiler/runtime"
printf '#include <math.h>\n#include "sloppy.h"\n'
for header in sloppy_sqlite.h sloppy_db.h; do
  printf '#line 1 "%s"\n' $header
  sed -E 's/^static //; s/^inline //' "$runtime/$header"
done
