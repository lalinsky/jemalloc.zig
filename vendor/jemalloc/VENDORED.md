jemalloc 5.4.0, from https://github.com/jemalloc/jemalloc/releases/download/5.4.0/jemalloc-5.4.0.tar.bz2

- sha256 of the tarball: 200776fac271093e7c2f21edd6d62657ecd2be578d9328633f2a86bfa6ef4f1d

Kept are `src/*.c`, `include` (with the `.in` templates configure fills in
and `msvc_compat`, which MinGW builds include too), `VERSION` and `COPYING`.
The files are unmodified. Left out are the C++ operators, configure and
its scripts, the docs, tests and build files.

`build.zig` generates what configure would: `jemalloc_defs.h` and
`jemalloc_internal_defs.h` from target properties, the other templates by
substitution, and the headers configure's shell scripts write from the list
of public functions.

`../private_namespace.h` renames jemalloc's internal symbols with the `je_`
prefix. Upstream's Makefile generates it with `nm` from the objects it
builds; this one is the union of what that gives on every supported target,
from:

    CC="zig cc -target <target>" ./configure --host=<triple> \
        --with-jemalloc-prefix=je_ --disable-cxx --disable-shared
    make build_lib_static

To upgrade:

- replace `src`, `include`, `VERSION` and `COPYING` with the new release's;
- run configure as above for each target, compare its
  `include/jemalloc/internal/jemalloc_internal_defs.h` and
  `include/jemalloc/jemalloc_defs.h` with what `zig build headers
  -Dtarget=<target>` installs, and update `build.zig` for new or changed
  defines;
- regenerate `private_namespace.h` from the `private_namespace.gen.h` files
  configure leaves;
- check upstream's Makefile.in for added or removed sources.
