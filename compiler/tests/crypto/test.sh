#!/usr/bin/env bash
# `import std/crypto`'s OpenSSL part: what's published, in known.slop, and what a program does with it, in use.slop, each under ASan and UBSan with leak checks and again
# in `--release`, as ASan bypasses the free lists. Passwords are Argon2id, which OpenSSL has from 3.2, so passwords.slop is run only with that, and with an older
# one it's checked that it doesn't build, and says why, while everything else here does. The `openssl` tool checks the signatures use.slop makes, and what a
# program pays is checked by what it links.
# The part that needs no OpenSSL has its known answers in tests/run/crypto*.slop, which run here in both ways too, and cross.slop is that part against the system's
# own tools: `sha1sum` and the like, `openssl` and `base32`, with each hash taken by a file's path too. mutants.tsv is the list for tests/mutate.sh.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if ! pkg-config --exists libcrypto; then
    skip_all "tests/crypto: pkg-config can't find libcrypto"
fi
work=$PWD/build/crypto
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
test_area="crypto"

# What a program prints against its `// expect:` lines.
expected() { # a program, the file to compare with, how it ended, and its directory if that isn't this one
    local name=$1 output=$2 code=$3
    sed -n 's|.*// expect: ||p' "${4:-tests/crypto}/$name.slop" >"$work/$name.wanted"
    if [ "$code" -eq 0 ] && cmp -s "$output" "$work/$name.wanted"; then
        pass "$flavour: $name: $(wc -l <"$work/$name.wanted") lines as they should be"
    else
        fail "$flavour: $name, with exit $code:"
        diff "$work/$name.wanted" "$output" | head -20
    fi
}

# Keys it mustn't read: one with a passphrase, RSA of 1024 bits, and another curve. Its output says each.
openssl genpkey -algorithm ed25519 -aes256 -pass pass:secret -out "$work/encrypted.pem" 2>/dev/null
openssl genpkey -algorithm rsa -pkeyopt rsa_keygen_bits:1024 -out "$work/rsa1024.pem" 2>/dev/null
openssl genpkey -algorithm ec -pkeyopt ec_paramgen_curve:P-384 -out "$work/p384.pem" 2>/dev/null
refused=("$work/encrypted.pem" "$work/rsa1024.pem" "$work/p384.pem")

# Ubuntu 24.04's is 3.0.
openssl_is=$(pkg-config --modversion libcrypto)
if pkg-config --atleast-version=3.2 libcrypto; then argon2=true; else argon2=false; fi

for flavour in sanitize release; do
    if $argon2; then
        build/sloppy build "--$flavour" -o "$work/passwords-$flavour" tests/crypto/passwords.slop || exit 1
        timeout -k 5 300 "$work/passwords-$flavour" >"$work/passwords.out" 2>&1
        expected passwords "$work/passwords.out" $?
    fi
    for program in known use; do
        build/sloppy build "--$flavour" -o "$work/$program-$flavour" "tests/crypto/$program.slop" || exit 1
    done
    timeout -k 5 120 "$work/known-$flavour" >"$work/known.out" 2>&1
    expected known "$work/known.out" $?
    timeout -k 5 120 "$work/use-$flavour" "${refused[@]}" >"$work/use.out" 2>"$work/use.err"
    code=$?
    # The refused keys come first among what isn't expected, and the rest has to be as written.
    grep -v '^/' "$work/use.out" >"$work/use.rest"
    expected use "$work/use.rest" "$code"
    [ "$code" -eq 0 ] || tail -20 "$work/use.err"
    for key in "${refused[@]}"; do
        if grep -qF "$key: this isn't a key that can be used: this isn't a \`PRIVATE KEY\` PEM without a passphrase, or it has to be Ed25519, P-256, or RSA of 2048 to 8192 bits" "$work/use.out"; then
            pass "$flavour: $(basename "$key") is refused"
        else
            fail "$flavour: $(basename "$key") isn't refused as it should be"
        fi
    done
    for program in crypto crypto_hashes crypto_blake3_sha3 crypto_pieces crypto_encodings crypto_otp; do
        build/sloppy build "--$flavour" -o "$work/$program-$flavour" "tests/run/$program.slop" || exit 1
        timeout -k 5 300 "$work/$program-$flavour" >"$work/$program.out" 2>"$work/$program.err"
        expected "$program" "$work/$program.out" $? tests/run
    done
    build/sloppy build "--$flavour" -o "$work/cross-$flavour" tests/crypto/cross.slop || exit 1
done
if timeout -k 5 120 build/sloppy test tests/ok/crypto_otp.slop >"$work/otp_test.out" 2>&1; then pass "one-time codes follow a test's clock"; else fail "one-time codes and a test's clock"; tail -20 "$work/otp_test.out"; fi

# Against the system's own tools: files of each length around a block's edges, twenty of random lengths and a large one. Their hashes and HMACs are compared with
# `sha1sum` and the others and with `openssl dgst`, their base32 and base64 with `base32` and `base64`, and what those wrote has to read back as the file.
tools=(sha1sum sha256sum sha384sum sha512sum openssl base32 base64)
missing=""
for tool in "${tools[@]}"; do command -v "$tool" >/dev/null || missing="$missing $tool"; done
if [ -n "$missing" ]; then
    echo "SKIPPED the comparison with the system's tools: there's no$missing"
else
    mkdir -p "$work/data"
    lengths="0 1 55 56 63 64 65 111 112 119 120 127 128 129 1000000"
    for _ in $(seq 20); do lengths="$lengths $((RANDOM % 3000))"; done
    paths=()
    : >"$work/tools.txt"
    for n in $lengths; do
        path=$work/data/${#paths[@]}-$n
        head -c "$n" /dev/urandom >"$path"
        paths+=("$path")
        for hash in sha1 sha256 sha384 sha512; do
            echo "$hash $path $("${hash}sum" "$path" | cut -d' ' -f1)" >>"$work/tools.txt"
            echo "hmac-$hash $path $(openssl dgst "-$hash" -hmac "a key for the tools" "$path" | sed 's/.*= //')" >>"$work/tools.txt"
            echo "file-$hash $path $("${hash}sum" "$path" | cut -d' ' -f1)" >>"$work/tools.txt"
            echo "pieces-hmac-$hash $path $(openssl dgst "-$hash" -hmac "a key for the tools" "$path" | sed 's/.*= //')" >>"$work/tools.txt"
        done
        for hash in sha3-256 sha3-512; do
            echo "$hash $path $(openssl dgst "-$hash" "$path" | sed 's/.*= //')" >>"$work/tools.txt"
        done
        base32 -w0 "$path" >"$path.b32"
        base64 -w0 "$path" >"$path.b64"
        echo "base32 $path $(cat "$path.b32")" >>"$work/tools.txt"
        echo "base64 $path $(cat "$path.b64")" >>"$work/tools.txt"
        echo "back $path true true" >>"$work/tools.txt"
    done
    for flavour in sanitize release; do
        "$work/cross-$flavour" files "${paths[@]}" >"$work/ours.txt" 2>"$work/cross.err"
        if cmp -s "$work/ours.txt" "$work/tools.txt"; then
            pass "$flavour: $(wc -l <"$work/tools.txt") hashes, HMACs and encodings of ${#paths[@]} files are what the system's tools make"
        else
            fail "$flavour: the system's tools make something else:"
            diff "$work/tools.txt" "$work/ours.txt" | cut -c1-300 | head -10
        fi
    done

    # A file of over 2 GiB, which is mostly a hole, by its path: what `sha256sum` makes of it, in a few megabytes. In `--release` only, as the sanitizers
    # would take minutes over it, and CRYPTO_BIG=0 leaves it out.
    if [ "${CRYPTO_BIG:-1}" != 0 ]; then
        head -c 70000 /dev/urandom >"$work/big"
        truncate -s $((2200 * 1048576 + 12345)) "$work/big"
        head -c 4321 /dev/urandom >>"$work/big"
        read -r digest peak <<<"$(timeout -k 5 300 "$work/cross-release" big "$work/big")"
        is "a file of 2.1 GiB hashed by its path is what sha256sum makes" "$(sha256sum "$work/big" | cut -d' ' -f1)" "$digest"
        if [ "${peak:-0}" -gt 0 ] 2>/dev/null && [ "$peak" -lt 32768 ]; then pass "and it took $peak kB at most"; else fail "hashing a file of 2.1 GiB took ${peak:-?} kB"; fi
        rm -f "$work/big"
    fi

    # PBKDF2, as `openssl kdf` makes it with each hash, in its pairs of capitals with colons between.
    : >"$work/kdf.txt"
    for hash in SHA1 SHA256 SHA384 SHA512; do
        echo "$hash $(openssl kdf -keylen 70 -kdfopt "digest:$hash" -kdfopt "pass:correct horse" -kdfopt "salt:battery staple" -kdfopt iter:1234 PBKDF2 2>/dev/null | tr -d ':\n' | tr A-F a-f)" >>"$work/kdf.txt"
    done
    is "PBKDF2 is what openssl makes" "$(cat "$work/kdf.txt")" "$("$work/cross-release")"

    # One-time codes, made again here as RFC 4226 has it: openssl's HMAC of the count as 8 bytes, 31 bits of it from where its last digit says, and their last
    # digits. For RFC 6238's first two times and ten random ones, with a random key. There's no `oathtool` to count on.
    code_for() { # the hash, the key in hex, the count, and how many digits
        local mac at
        mac=$(printf "$(printf '%016x' "$3" | sed 's/../\\x&/g')" | openssl dgst "-$1" -mac HMAC -macopt "hexkey:$2" | sed 's/.*= //')
        at=$((16#${mac: -1} * 2))
        printf "%0$4d" $(((16#${mac:at:8} & 0x7fffffff) % 10 ** $4))
    }
    key=$(openssl rand -hex 20)
    times="59 1111111109"
    for _ in $(seq 10); do times="$times $((RANDOM * 65536 + RANDOM))"; done
    : >"$work/codes.txt"
    for seconds in $times; do
        for hash in sha1 sha256 sha512; do
            for digits in 6 7 8; do
                echo "$hash $digits $seconds $(code_for "$hash" "$key" $((seconds / 30)) "$digits")" >>"$work/codes.txt"
            done
        done
    done
    # shellcheck disable=SC2086
    is "one-time codes are what openssl and arithmetic make" "$(cat "$work/codes.txt")" "$("$work/cross-release" otp "$key" $times)"
fi
if timeout -k 5 120 build/sloppy test tests/crypto/use.slop >"$work/test.out" 2>&1; then pass "its test blocks"; else fail "its test blocks"; tail -20 "$work/test.out"; fi

# What `openssl` makes of the signatures, which a program writes as files, with the message and the public key, into the directory it's given.
cat >"$work/signatures.slop" <<'EOF'
import std/crypto
import std/fs

fn main(args: List<string>): Result<void> {
  let into = args[0]
  let message = "what's signed"
  let rsa = crypto.privateKeyFromPem(try fs.readText("tests/jwt/keys/rsa.pem")).expect("an RSA key")
  let ed = crypto.privateKeyFromPem(try fs.readText("tests/jwt/keys/ed.pem")).expect("an Ed25519 key")
  try fs.writeText("${into}/message", message)
  try fs.writeBytes("${into}/rs256", crypto.sign(.RS256, rsa, message).expect("an RSA key"))
  try fs.writeBytes("${into}/ps256", crypto.sign(.PS256, rsa, message).expect("an RSA key"))
  try fs.writeBytes("${into}/ed25519", crypto.sign(.Ed25519, ed, message).expect("an Ed25519 key"))
  try fs.writeText("${into}/ed_public.pem", ed.publicKey().toPem())
  return Ok()
}
EOF
build/sloppy run "$work/signatures.slop" "$work" || exit 1
check "openssl signs the same RS256 signature" bash -c "openssl dgst -sha256 -sign tests/jwt/keys/rsa.pem '$work/message' | cmp -s - '$work/rs256'"
check "openssl checks the PS256 signature" openssl dgst -sha256 -sigopt rsa_padding_mode:pss -sigopt rsa_pss_saltlen:32 -verify tests/jwt/keys/rsa_public.pem -signature "$work/ps256" "$work/message"
check "openssl checks the Ed25519 signature" openssl pkeyutl -verify -rawin -pubin -inkey "$work/ed_public.pem" -in "$work/message" -sigfile "$work/ed25519"

# A program with passwords, with an OpenSSL older than 3.2, doesn't build, and says what it needs.
if ! $argon2; then
    skip "passwords.slop: OpenSSL $openssl_is has no Argon2id, which it has from 3.2"
    if build/sloppy build -o "$work/passwords" tests/crypto/passwords.slop >"$work/passwords.err" 2>&1; then
        fail "passwords.slop builds with OpenSSL $openssl_is, which has no Argon2id"
    elif grep -qF "are Argon2id, which OpenSSL has from 3.2" "$work/passwords.err"; then
        pass "passwords.slop doesn't build with OpenSSL $openssl_is, and says it needs 3.2"
    else
        fail "passwords.slop doesn't build with OpenSSL $openssl_is, and should say it needs 3.2:"
        tail -20 "$work/passwords.err"
    fi
fi

# What a program pays. One that hashes, derives and makes UUIDs needs no OpenSSL, and one that signs needs libcrypto and not libssl.
linked() { ldd "$1" | grep -qE "lib$2\."; }
XDG_CACHE_HOME=$work/cache-plain build/sloppy build --release -o "$work/plain" tests/crypto/plain.slop || exit 1
if linked "$work/plain" crypto; then fail "plain.slop links libcrypto"; else pass "plain.slop doesn't link libcrypto"; fi
# goes with the C path: only it compiles these into the cache. What a strict build links is looked at below.
if find "$work/cache-plain" -name 'sl_crypto_openssl.o' | grep -q .; then fail "plain.slop builds sl_crypto_openssl.c"; else pass "plain.slop doesn't build sl_crypto_openssl.c"; fi
carried build/sloppy tests/crypto/plain.slop "$work/plain.carries"
if [ -s "$work/plain.carries" ] && ! grep -q sl_openssl_ "$work/plain.carries"; then pass "plain.slop has nothing that calls it"; else fail "plain.slop has something that calls it"; fi
is "plain.slop works there" "$(sed -n 's|.*// expect: ||p' tests/crypto/plain.slop)" "$("$work/plain")"
if linked "$work/use-release" crypto && ! linked "$work/use-release" ssl; then pass "use.slop links libcrypto and not libssl"; else fail "use.slop should link libcrypto and not libssl"; fi
# Nor does one that signs and seals pay for passwords, which is what lets it build with OpenSSL 3.0, and one with passwords alone has none of the rest.
XDG_CACHE_HOME=$work/cache-use build/sloppy build -o "$work/use-alone" tests/crypto/use.slop || exit 1
if nm "$work/use-alone" | grep -q ' sl_openssl_sign$' && ! nm "$work/use-alone" | grep -q 'argon2\|EVP_KDF_'; then pass "use.slop has nothing of passwords"; else fail "use.slop has something of passwords"; fi
if $argon2; then
    XDG_CACHE_HOME=$work/cache-passwords build/sloppy build -o "$work/passwords-alone" tests/crypto/passwords.slop || exit 1
    if nm "$work/passwords-alone" | grep -q ' sl_openssl_argon2_hash$' && ! nm "$work/passwords-alone" | grep 'sl_openssl_' | grep -v argon2 | grep -q .; then pass "passwords.slop has nothing that signs or seals"; else fail "passwords.slop has something that signs or seals"; fi
fi
# Nor does a program pay for a hash it doesn't take. plain.slop has SHA-256 alone, so it has neither SHA-512's first round constant in it nor the five words SHA-1
# starts from, which a program with every hash has both of.
has_bytes() { LC_ALL=C grep -qaF "$(printf "$2")" "$1"; }
sha512_round='\x22\xae\x28\xd7\x98\x2f\x8a\x42'
sha1_start='\x01\x23\x45\x67\x89\xab\xcd\xef\xfe\xdc\xba\x98\x76\x54\x32\x10\xf0\xe1\xd2\xc3'
if has_bytes "$work/plain" "$sha512_round" || has_bytes "$work/plain" "$sha1_start"; then fail "plain.slop has SHA-512 or SHA-1 in it"; else pass "plain.slop has neither SHA-512 nor SHA-1 in it"; fi
if has_bytes "$work/crypto_hashes-release" "$sha512_round" && has_bytes "$work/crypto_hashes-release" "$sha1_start"; then pass "and a program that takes them has both"; else fail "a program with every hash should have SHA-512's constants and SHA-1's start in it"; fi
# Nor for BLAKE3 or SHA-3 by way of `hasher` or `hmac`: crypto_hashes.slop has every `Hash`, and neither Keccak's third round constant nor BLAKE3's sixth message
# order, which crypto_blake3_sha3.slop has. The round constant has NULs in it, which `has_bytes` drops, so these are Perl patterns, with no line break in them.
has_pattern() { LC_ALL=C grep -qaUP "$2" "$1"; }
keccak_round='\x8a\x80\x00\x00\x00\x00\x00\x80'
blake3_order='\x09\x0e\x0b\x05\x08\x0c\x0f\x01\x0d\x03'
if has_pattern "$work/crypto_hashes-release" "$keccak_round" || has_pattern "$work/crypto_hashes-release" "$blake3_order" || has_pattern "$work/plain" "$keccak_round" || has_pattern "$work/plain" "$blake3_order"; then fail "a program with only the SHA-1 and SHA-2 hashes has SHA-3 or BLAKE3 in it"; else pass "a program with only the SHA-1 and SHA-2 hashes has neither SHA-3 nor BLAKE3 in it"; fi
if has_pattern "$work/crypto_blake3_sha3-release" "$keccak_round" && has_pattern "$work/crypto_blake3_sha3-release" "$blake3_order"; then pass "and one that takes them has both"; else fail "a program that takes BLAKE3 and SHA-3 should have their constants in it"; fi
if linked "$work/crypto_otp-release" crypto ||linked "$work/crypto_hashes-release" crypto; then fail "one-time codes or the hashes link libcrypto"; else pass "one-time codes, PBKDF2 and the hashes don't link libcrypto"; fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED crypto: $failures"
    exit 1
fi
echo "ok crypto"
