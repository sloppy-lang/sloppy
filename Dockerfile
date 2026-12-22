# The image to build Sloppy programs in, on Alpine: the compiler with its kit, and static libraries, and what comes out needs nothing else.
# The site's install page (site/src/content/docs/install.mdx) says what to do with it, and compiler/test_alpine.sh for what's checked.
#
#   docker build -t sloppy-build:0 .
#   docker run --rm -v "$PWD:/src" sloppy-build:0 sloppy build --release --static -o app app.slop
#
# And the release archive for Alpine, sloppy-linux-ARCH-musl.tar.gz, with the same compiler and kit, for the architecture it's run on:
#
#   docker build --target archive --build-arg COMMIT=g$(git rev-parse --short HEAD) --output compiler/build/release .
FROM alpine:3.22.6@sha256:5291449c3df73caf6ed85e649dec1b9e818b39a5d8c871e97afc13e9cd5e8fa8 AS alpine

# Odin, LLVM's headers and python3 are only needed to make the compiler and its kit. The kit's LLVM writer is built against LLVM 20, the newest
# this Alpine has, as a shared library, which is there where a program is built too (llvm20-libs).
FROM alpine AS compiler
RUN apk add --no-cache bash clang20 curl findutils g++ libpq-dev llvm20-dev make musl-dev openssl openssl-dev pkgconf python3 sqlite-dev unzip
ADD --checksum=sha256:f72a045c956c6fe09937d8283b9a3a69ca11197993a6cee8bdaf1ed5205e9f13 https://codeload.github.com/odin-lang/Odin/tar.gz/refs/tags/dev-2026-10 /odin.tar.gz
RUN mkdir /odin && tar -xzf /odin.tar.gz -C /odin --strip-components=1 && cd /odin && CXX=clang++-20 ./build_odin.sh release
COPY compiler /sloppy/compiler
ARG COMMIT=
RUN cd /sloppy/compiler && mkdir -p build && sql/deps.sh && \
    /odin/odin build src -out:build/sloppy -o:speed -source-code-locations:filename ${COMMIT:+"-define:SLOPPY_COMMIT=$COMMIT"}
# Without the sanitizers' runtimes, which musl has none of. It names nothing of this image's but by where a build finds it, so the archive's
# works on another Alpine.
RUN cd /sloppy/compiler && KIT_PORTABLE=1 kit/build.sh --no-sanitizers

# The compiler's own tests, on musl: compiler/test_alpine.sh --suite.
FROM compiler AS test
RUN apk add --no-cache coreutils findutils gawk grep libpq-dev openssl-dev openssl-libs-static pkgconf postgresql17-client procps-ng python3 sed sqlite-dev sqlite-static tzdata util-linux && adduser -D sloppy
COPY . /sloppy
RUN chown -R sloppy /sloppy && sed -i 's/-lpgcommon -lpgport/-lpgcommon_shlib -lpgport_shlib/' /usr/lib/pkgconfig/libpq.pc
ENV PATH=/odin:$PATH

FROM compiler AS pack
RUN mkdir /out && tar -czf "/out/sloppy-linux-$(uname -m)-musl.tar.gz" --exclude='*.inputs' -C /sloppy/compiler/build sloppy kit

FROM scratch AS archive
COPY --from=pack /out/ /

# A build starts no C compiler. clang is for a package's own C (`link "x.c"`) and C's headers, which it prepares, once each; it brings the
# shared LLVM the kit's writer uses, the linker, and GCC's startup files.
FROM alpine AS build
RUN apk add --no-cache clang20 libpq-dev musl-dev openssl-dev openssl-libs-static pkgconf sqlite-dev sqlite-static tzdata
# It names the static libraries meant for programs, and libpq.a needs the ones meant for libpq.
RUN sed -i 's/-lpgcommon -lpgport/-lpgcommon_shlib -lpgport_shlib/' /usr/lib/pkgconfig/libpq.pc
COPY --from=compiler /sloppy/compiler/build/sloppy /usr/local/bin/sloppy
COPY --from=compiler /sloppy/compiler/build/kit /usr/local/lib/sloppy/kit
WORKDIR /src
