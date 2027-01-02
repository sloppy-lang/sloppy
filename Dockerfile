# The image to build Sloppy programs in: Alpine, with the compiler and its kit as a release has them, and nothing else a build needs. The kit has
# LLVM, a linker, a clang for a package's own C, and musl with static OpenSSL, SQLite, libpq and libpg_query (compiler/kit/libs.sh), so what comes
# out is one static file. For a desktop app, which can't be static, it has glibc's names to link with and SDL (compiler/kit/gooey.sh).
# The site's install page (site/src/content/docs/install.mdx) says what to do with it, and compiler/test_alpine.sh for what's checked.
#
#   docker build -t sloppy-build:0 .
#   docker run --rm -v "$PWD:/src" sloppy-build:0 sloppy build --release -o app app.slop
#
# LLVM's own release is fetched for it once, 1.9 GB, of which compiler/kit/llvm.sh keeps a part. With that part in DIR/llvm-22 already,
# `--build-context llvm=DIR` uses it.
#
# And the release archive for Alpine itself, sloppy-linux-ARCH-musl.tar.xz, whose compiler and kit are built with musl and Alpine's packages, for the
# architecture it's run on:
#
#   docker build --target archive --build-arg COMMIT=g$(git rev-parse --short HEAD) --output compiler/build/release .
FROM alpine:3.22.6@sha256:5291449c3df73caf6ed85e649dec1b9e818b39a5d8c871e97afc13e9cd5e8fa8 AS alpine

# The compiler on musl, for the archive and the tests. Odin and LLVM's headers are only needed to make the compiler and its kit. The kit's
# LLVM writer is built against LLVM 20, the newest this Alpine has, as a shared library, which has to be there where a program is built (llvm20-libs).
FROM alpine AS compiler
RUN apk add --no-cache bash clang20 curl findutils g++ libpq-dev llvm20-dev make musl-dev openssl openssl-dev pkgconf sqlite-dev unzip
ADD --checksum=sha256:f72a045c956c6fe09937d8283b9a3a69ca11197993a6cee8bdaf1ed5205e9f13 https://codeload.github.com/odin-lang/Odin/tar.gz/refs/tags/dev-2026-10 /odin.tar.gz
RUN mkdir /odin && tar -xzf /odin.tar.gz -C /odin --strip-components=1 && cd /odin && CXX=clang++-20 ./build_odin.sh release
ENV PATH=/odin:$PATH
COPY compiler /sloppy/compiler
ARG COMMIT=
RUN cd /sloppy/compiler && mkdir -p build && sql/deps.sh && \
    odin build src -out:build/sloppy -o:speed -source-code-locations:filename ${COMMIT:+"-define:SLOPPY_COMMIT=$COMMIT"}
# Without the sanitizers' runtimes, which musl has none of. It names nothing of this image's but by where a build finds it, so the archive's
# works on another Alpine.
RUN cd /sloppy/compiler && ODIN=/odin/odin KIT_PORTABLE=1 kit/build.sh --no-sanitizers

# The compiler's own tests, on musl: compiler/test_alpine.sh --suite.
FROM compiler AS test
RUN apk add --no-cache coreutils findutils gawk grep libpq-dev openssl-dev openssl-libs-static pkgconf postgresql17-client procps-ng python3 sed sqlite-dev sqlite-static tzdata util-linux && adduser -D sloppy
COPY . /sloppy
RUN chown -R sloppy /sloppy && sed -i 's/-lpgcommon -lpgport/-lpgcommon_shlib -lpgport_shlib/' /usr/lib/pkgconfig/libpq.pc

FROM compiler AS pack
RUN apk add --no-cache xz && mkdir /out && tar -cf - --exclude='*.inputs' -C /sloppy/compiler/build sloppy kit | xz -T0 -9 >"/out/sloppy-linux-$(uname -m)-musl.tar.xz"

FROM scratch AS archive
COPY --from=pack /out/ /

# What release.sh makes for Linux with glibc, on the oldest it's for, Ubuntu 22.04's 2.35, as .github/workflows/release.yml builds it.
FROM ubuntu:22.04@sha256:f8094bc50f643efc04935a4bc01e4050c7e117cfaefc6653c8215aa876f7762f AS ubuntu
# Each step that installs packages fetches the list of them first. Docker can have an earlier step in its cache, and Ubuntu doesn't keep the
# versions that an old list names.
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends ca-certificates curl xz-utils >/dev/null

FROM ubuntu AS llvm
COPY compiler/kit/llvm.sh /
RUN /llvm.sh /llvm-22

FROM ubuntu AS toolchain
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends binutils bison bzip2 flex g++-12 gcc libpq-dev libsqlite3-dev libssl-dev make openssl perl \
    pkg-config unzip zstd >/dev/null
# What kit/gooey.sh builds SDL against: only headers.
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends cmake ninja-build libdbus-1-dev libdecor-0-dev libegl-dev libgl-dev \
    libgles-dev libwayland-dev libx11-dev libxcb1-dev libxcursor-dev libxext-dev libxfixes-dev libxi-dev libxkbcommon-dev libxrandr-dev libxrender-dev \
    libxss-dev libxtst-dev wayland-protocols >/dev/null
RUN case "$(uname -m)" in \
    x86_64) odin=amd64 odin_sha256=c3c8b095621fd0c75f7f73e3a0829f1b4d45324225f20ba11ed8dc4da310a8ab zig_sha256=02aa270f183da276e5b5920b1dac44a63f1a49e55050ebde3aecc9eb82f93239 ;; \
    aarch64) odin=arm64 odin_sha256=99c43e9670a285901d6cfee5f56197b74c7d6f7c537b35ecba0c1b44ac2e4df8 zig_sha256=958ed7d1e00d0ea76590d27666efbf7a932281b3d7ba0c6b01b0ff26498f667f ;; \
    esac && mkdir /odin /zig && \
    curl -fsSL -o /odin.tar.gz "https://github.com/odin-lang/Odin/releases/download/dev-2026-10/odin-linux-$odin-dev-2026-10.tar.gz" && \
    curl -fsSL -o /zig.tar.xz "https://ziglang.org/download/0.15.2/zig-$(uname -m)-linux-0.15.2.tar.xz" && \
    echo "$odin_sha256  /odin.tar.gz" | sha256sum -c && echo "$zig_sha256  /zig.tar.xz" | sha256sum -c && \
    tar -xzf /odin.tar.gz -C /odin --strip-components=1 && tar -xJf /zig.tar.xz -C /zig --strip-components=1 && rm /odin.tar.gz /zig.tar.xz
ENV PATH=/llvm-22/bin:/odin:/zig:$PATH
# The libraries, apart from the compiler's sources, so a change to those doesn't build them again.
COPY compiler/kit/libs.sh compiler/kit/gooey.sh /sloppy/compiler/kit/
COPY compiler/sql/deps.sh /sloppy/compiler/sql/
RUN cd /sloppy/compiler && kit/libs.sh "$(uname -m)-linux-musl" && kit/libs.sh "$(uname -m)-linux-gnu" && kit/gooey.sh "$(uname -m)-linux-gnu" && ZIG=zig sql/deps.sh cross "$(uname -m)-linux-gnu.2.28"
COPY --from=llvm /llvm-22 /llvm-22

FROM toolchain AS release
COPY compiler /sloppy/compiler
ARG COMMIT=
RUN cd /sloppy/compiler && COMMIT=$COMMIT KIT_LLVM=/llvm-22 ./release.sh "$(uname -m)-linux-gnu.2.28"
# As it goes in the image, from the archive itself. Alpine has no glibc, so what of it the compiler and the kit's programs are linked with goes
# beside them, where glibc's loader looks. What they build has none of it.
RUN mkdir -p /image/usr/local/bin /image/usr/local/lib/sloppy /image/usr/share/licenses/glibc && cd /image/usr/local && \
    tar -xJf /sloppy/compiler/build/release/*.tar.xz -C lib/sloppy && mv lib/sloppy/sloppy bin/ && \
    ldd bin/sloppy lib/sloppy/kit/*.so lib/sloppy/kit/ld.lld lib/sloppy/kit/clang/bin/clang | grep -oE '/lib[^ ]+' | sort -u | grep -v 'sloppy/kit' | xargs cp -L --parents -t /image && \
    cp /usr/share/doc/libc6/copyright /image/usr/share/licenses/glibc/

FROM alpine AS build
RUN apk add --no-cache tzdata
COPY --from=release /image /
WORKDIR /src
