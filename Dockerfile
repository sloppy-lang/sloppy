# The image to build Sloppy programs in, on Alpine: the compiler, a C compiler and static libraries, and what comes out needs nothing else.
# The site's install page (site/src/content/docs/install.mdx) says what to do with it, and compiler/test_alpine.sh for what's checked.
#
#   docker build -t sloppy-build:0 .
#   docker run --rm -v "$PWD:/src" sloppy-build:0 sloppy build --release --static -o app app.slop
FROM alpine:3.22.6@sha256:5291449c3df73caf6ed85e649dec1b9e818b39a5d8c871e97afc13e9cd5e8fa8 AS alpine

# Odin and LLVM are only needed to make the compiler.
FROM alpine AS compiler
RUN apk add --no-cache bash clang20 curl g++ llvm20-dev make musl-dev openssl unzip
ADD --checksum=sha256:f72a045c956c6fe09937d8283b9a3a69ca11197993a6cee8bdaf1ed5205e9f13 https://codeload.github.com/odin-lang/Odin/tar.gz/refs/tags/dev-2026-10 /odin.tar.gz
RUN mkdir /odin && tar -xzf /odin.tar.gz -C /odin --strip-components=1 && cd /odin && CXX=clang++-20 ./build_odin.sh release
COPY compiler /sloppy/compiler
RUN cd /sloppy/compiler && mkdir -p build && sql/deps.sh && /odin/odin build src -out:build/sloppy -o:speed

# The compiler's own tests, on musl: compiler/test_alpine.sh --suite.
FROM compiler AS test
RUN apk add --no-cache coreutils findutils gawk grep libpq-dev openssl-dev openssl-libs-static pkgconf postgresql17-client procps-ng python3 sed sqlite-dev sqlite-static tzdata util-linux && adduser -D sloppy
COPY . /sloppy
RUN chown -R sloppy /sloppy && sed -i 's/-lpgcommon -lpgport/-lpgcommon_shlib -lpgport_shlib/' /usr/lib/pkgconfig/libpq.pc
ENV PATH=/odin:$PATH

FROM alpine AS build
RUN apk add --no-cache gcc libpq-dev musl-dev openssl-dev openssl-libs-static pkgconf sqlite-dev sqlite-static tzdata
# It names the static libraries meant for programs, and libpq.a needs the ones meant for libpq.
RUN sed -i 's/-lpgcommon -lpgport/-lpgcommon_shlib -lpgport_shlib/' /usr/lib/pkgconfig/libpq.pc
COPY --from=compiler /sloppy/compiler/build/sloppy /usr/local/bin/sloppy
ENV SLOPPY_CC=gcc
WORKDIR /src
