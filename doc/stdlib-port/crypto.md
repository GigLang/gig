# Port notes: `std.crypto`

Original: `lib/std/crypto.zig` and `lib/std/crypto/*.zig` (`git show master:lib/std/crypto/<file>.zig`). Gig:
`lib/std/crypto.gig` and `lib/std/crypto/*.gig`, exported as `std.crypto`. The tests are in the module files,
run them with

```sh
gig test --test-filter crypto --zig-lib-dir lib --cache-dir "$(mktemp -d)" lib/std/std.gig
```

(`test/gig/stdlib/crypto.gig` is the one-line `// MODE: test-std crypto` entry of the full suite).

## The shape of the API

* A hasher (or MAC, or stateful cipher) is a `unique` struct: `init(options)` returns it, `update(h, bytes)`
  takes it and returns the next one, `final(h)` consumes it and returns the digest as `[digest_length]u8`
  (there are no out parameters in Gig). `hash(bytes, options)` is the one-shot form and returns the digest.
  Zig's names (`block_length`, `digest_length`, `Options`, `peek`, `mac_length`, ...) are kept. `final` replaces
  both `final(out)` and `finalResult()`; `peek(&h)` reads the digest of the data so far from a borrow.
* Output of a length known at compile time is `[n]u8` (`Shake128.hash(bytes, 32, .{})`,
  `Blake3.finalXof(&h, n)`, `HkdfSha256.expand(n, ctx, prk)`, `pbkdf2(dk_len, ...)`); lengths only known at run
  time return a `unique OwnedSlice(u8)` from an allocator (`pbkdf2Alloc`, `random.bytesAlloc`).
* `Hmac(Hash)` holds the inner hasher in a `unique Hash` field; any hasher with `block_length`,
  `digest_length`, `init(.{})`, `update` and `final` can be its `Hash`.

## How the code is built

Everything that fills a buffer goes through the scratch-cell pattern of `doc/stdlib-porting.md`
("Writing into memory"). `lib/std/crypto/internal.gig` (private) has the shared pieces: `rotr`/`rotl`,
`readInt`/`loadInt`, and the buffering step of the block hashes, `absorb` (Merkle-Damgard: a block is
compressed as soon as it is complete) and `absorbKeepLast` (a block is compressed only when more input follows:
BLAKE2, SHA-3, BLAKE3), which take the compression function as a compile-time argument. Compression
functions are `unsafe fn(state, block_ptr)` over a scratch message schedule; each is a tail-recursive loop, so
there is no stack growth and no `var`. Hashing ten million bytes in updates of 1 KiB takes, in the default
build of the native backend: MD5 0.09 s, SHA-512 0.13 s, BLAKE2b 0.14 s, SHA-1 0.15 s, SHA-256 0.20 s, BLAKE3
0.21 s, BLAKE2s 0.23 s, SHA3-256 0.43 s (about 25 to 100 MB/s).

## Ported

| Gig file | Zig file | Covers | Deviations | Tests |
|---|---|---|---|---|
| `crypto/sha2.gig` | `sha2.zig` | `Sha224`, `Sha256`, `Sha384`, `Sha512`, `Sha256T192`, `Sha512T224`, `Sha512T256`, `Sha512_224`, `Sha512_256` | the IVs of `Sha512_224/256` are constants, not computed at comptime (see below); no SHA-NI/ARM-SHA2 assembly; `peek` borrows | Zig's known answers for each, streaming, aligned final, one million `a`, uneven updates, the recomputation of the two truncated IVs |
| `crypto/md5.gig` | `md5.zig` | `Md5` (`hash`, `hashResult`) | as above | Zig's known answers, streaming, aligned final, one million `a`, uneven updates |
| `crypto/Sha1.gig` | `Sha1.zig` | `Sha1` (the file is the struct, as in Zig) | as above | Zig's known answers, streaming, aligned final, one million `a`, uneven updates |
| `crypto/blake2.gig` | `blake2.zig` | `Blake2s(bits)`, `Blake2b(bits)` and the `Blake2s128..256`, `Blake2b128..512` names; key, salt, personalization (`context`), `expected_out_bits` | `Options.key` is a borrowed slice; the `comptime` tests are not ported | known answers for each size from `hashlib` (same values as Zig's), streaming, salted/personalized, keyed, one million `a`, uneven updates |
| `crypto/keccak_p.gig` | `keccak_p.zig` | `KeccakF(f)`, `State(f, capacity, rounds)`: absorb, pad, fillBlock, squeeze | plain value types (every step returns the new state); `squeeze(n)` returns the new state and `[n]u8`; no debug-mode transition tracker, `secureZero`, `clear`, `asBytes`, `endianSwap`, `setBytes`, `xorBytes` | Keccak-f800 and Keccak-f1600 permutation vectors, multi-squeeze |
| `crypto/sha3.gig` | `sha3.zig` | `Sha3_224/256/384/512`, `Keccak256/512`, `Keccak(f, bits, delim, rounds)`, `Shake128/256`, `TurboShake128/256`, `TurboShake(level, delim)` | XOF output length is a compile-time argument; `squeeze` returns the next state with the bytes | Zig's known answers, streaming, aligned finals, SHAKE multi-squeeze across blocks, TurboSHAKE-128, the 613-byte streaming test |
| `crypto/blake3.gig` | `blake3.zig` | `Blake3`: `init` (plain and keyed), `initKdf`, `update`, `final`, `finalXof`, `finalizeSeek`, `hash`, `hashXof` | portable single-chunk algorithm only (no SIMD subtree compression, no `hashParallel`); output length of XOF is a compile-time argument | the 22 reference vectors of Zig in all three modes (131-byte outputs, up to 102400 bytes of input), seek, uneven updates |
| `crypto/hmac.gig` | `hmac.zig` | `Hmac(Hash)`, `HmacMd5`, `HmacSha1`, `sha2.HmacSha224/256/384/512` | `create(msg, key)` returns the tag | Zig's three vectors, SHA-224/384/512, SHA-3, keys of 63..131 bytes (checked against Python's `hmac`) |
| `crypto/hkdf.gig` | `hkdf.zig` | `Hkdf(Hmac)`, `HkdfSha256`, `HkdfSha512` | `expand(n, ctx, prk)` returns `[n]u8` | Zig's RFC 5869 vector, RFC test cases 2 and 3, SHA-512, the longest output (255 blocks), SHA3-512 |
| `crypto/pbkdf2.gig` | `pbkdf2.zig` | `pbkdf2` (`pwhash.pbkdf2`) | `pbkdf2(dk_len, ...)` returns `[dk_len]u8`; `pbkdf2Alloc` for run-time lengths | RFC 6070 (all but the 16M-iteration one, which Zig also skips), SHA-256/SHA-512 against `hashlib`, errors |
| `crypto/timing_safe.gig` | `timing_safe.zig` | `eql`, `compare`, `add`, `sub`; `crypto.utils.timingSafe*` aliases | arrays only (no vectors); `add`/`sub` take and return arrays and report the carry; no `classify`/`declassify` | Zig's `eql`/`compare` tests, add/sub round trips and carries in both byte orders |
| `crypto/errors.gig` | `errors.zig` | all the error sets | none | (compile only) |
| `crypto/random.gig` | `Io.randomSecure` | `bytes(n)`, `int(T)`, `bytesAlloc(allocator, n)` over the `getrandom` syscall (x86_64, aarch64) | not in `std.crypto` in Zig any more (it is `std.Io.random`); returns `error.EntropyUnavailable` where there is no syscall | draws differ, long draws, allocated draw |
| `crypto/poly1305.gig` | `poly1305.zig` | `Poly1305` (`onetimeauth.Poly1305`): `init`, `update`, `pad`, `final`, `create` | `unique` value; key by value; no `secureZero` | RFC 7439 vector, the final-reduction vector of Zig, every length around the 16-byte blocks, streaming, `pad` (against `cryptography`/OpenSSL) |
| `crypto/chacha20.gig` | `chacha20.zig` | `ChaCha20/12/8IETF`, `ChaCha20/12/8With64BitNonce`, `XChaCha20/12/8IETF`, `ChaCha20/12/8Poly1305`, `XChaCha20/12/8Poly1305` (`stream.chacha`, `aead.chacha_poly`) | `xor(in, ...)` takes and returns an array (`in: anytype`), `stream(n, ...)` returns `[n]u8`, `xorAlloc` for run-time lengths; `encrypt(m, ad, npub, k)` returns `Sealed(n)` (`.c` and `.tag`), `decrypt(c, tag, ad, npub, k)` returns the message or `error.AuthenticationFailed`; portable implementation only (no vectors) | RFC 7439 sunscreen vector, all rounds counts and every length around the 64-byte blocks against a Python reference that agrees with OpenSSL for 20 rounds, 64-bit counter carry, XChaCha vectors of Zig, RFC 8439 AEAD seal/open with every kind of corruption, run-time length |
| `crypto/aes.gig` | `aes.zig`, `aes/soft.zig` | `Aes128`, `Aes256` (`core.aes`): `initEnc(key).encrypt(block)`, `initDec(key).decrypt(block)`, `xor` (counter mode helper), `round_keys` | constant-time arithmetic S-box instead of the tables, bitsliced code, AES-NI and ARM code of Zig; blocks by value; no `Block`/`BlockVec`/`*Wide` | FIPS 197 appendices B, C.1, C.3, the key schedules of A.1 and A.3, the S-box, 12 random keys and blocks against OpenSSL, in both directions |
| `crypto/internal.gig`, `crypto/test.gig` | `test.zig` | private helpers; the test helpers `assertEqual`, `assertEqualHash` | `assertEqual` compares the hex text | |

`crypto.gig` also has two cross-checks over the hashes: random data cut at random places gives the one-shot
digest, and the digest of the concatenated digests of the first 300 prefixes of a message (every message length
from 0 to 299, so every block and padding boundary) matches Python's `hashlib`.

## Not ported

| Module or function | Size | Reason | Kind |
|---|---|---|---|
| comptime hashing (the `comptime` tests of `blake2.zig`, `Sha512_224/256` IVs computed at comptime) | small | the compression functions are `unsafe` raw-pointer cores over scratch memory, which is not evaluated at comptime (see `WALL` comments); the two IVs are constants checked by a run-time test | WALL-LANGUAGE |
| vectorized and CPU-instruction paths (`sha2` SHA-NI/ARM, `blake3` SIMD, `chacha20` vectors, `aes` AES-NI/ARM, `aes/bitsliced.zig`) | large | no `@Vector` and no feature-specific inline assembly in the library | WALL-DESIGN |
| `Blake3.hashParallel`, `std.Thread` use | 100 lines | needs `std.Io.Group` | DEPENDS (Io batch) |
| `sha3.CShake`, `KMac`, `TupleHash`, `kangarootwelve.zig` (`KT128`, `KT256`) | 800 lines | not needed by the priorities; build on `Shake` and `Keccak` as ported (they need `[]u8` concatenation and a run-time output length API for XOFs) | EFFORT |
| `auth.siphash`, `auth.cmac`, `auth.cbc_mac`, `auth.aegis`, `hash_composition` | 1500 lines | not done | EFFORT |
| `ascon.zig`, `isap.zig`, `salsa20.zig`, `aes_gcm.zig`, `aes_ocb.zig`, `aes_ccm.zig`, `aes_siv.zig`, `aes_gcm_siv.zig`, `modes.zig`, `ghash_polyval.zig` | 4000 lines | not done; the AES block functions and Poly1305 they need are ported | EFFORT |
| `25519/`, `pcurves/`, `ecdsa.zig`, `ff.zig`, `ml_kem.zig`, `ml_dsa.zig`, `argon2.zig`, `bcrypt.zig`, `scrypt.zig`, `phc_encoding.zig` | 20000 lines | big-integer and curve arithmetic; `argon2`/`scrypt` also need large work buffers and threads | EFFORT |
| `tls.zig`, `Certificate.zig`, `Certificate/Bundle*.zig` | 6000 lines | need `std.Io`, `std.net`, `std.fs`, `std.fmt`, time | DEPENDS (Io and fs batches) |
| `crypto.secureZero`, `SideChannelsMitigations`, `timing_safe.classify/declassify` | small | `volatile` slices and Valgrind client requests do not exist; a consumed `unique` value cannot be observed afterwards | OUT-OF-SCOPE |

## Language and compiler findings

| Operation | Symptom | Instead |
|---|---|---|
| `const a = "ab" ** 3;` (compiler finding: probably the tokenizer reads `**` as two operators; `++` works) | `binary operator '*' has whitespace on one side, but not the other` | `const x: [1000]u8 = @splat('a')` |
| `Target.Cpu.Arch.endian()` | no such member | `internal.native_endian` lists the big-endian architectures |
| a safe function that takes a raw pointer to build an array (`arrayGenerateCtx` with a callback that dereferences it) | the callback must be safe: `arrayGenerateCtx` calls it outside `unsafe` | pass a slice (`block[0..n]` in `unsafe`) or a copy of the data as the context |
| two separate anonymous struct types for the context and the parameter of the callback | `expected type '...f__struct_350', found '...struct_349'` | name the context type (`fn Ctx(comptime N: usize) type`) |
| `const d = comptime Sha256.hash("abc", .{});` | `unable to evaluate comptime expression` at `dst[i] = src[i]` ("operation is runtime due to this operand"): a raw-pointer write into a local scratch struct is not evaluated at comptime | none; compute at run time (compiler finding: the comptime evaluator does not do raw-pointer writes into a local scratch struct) |
| `std.testing.refAllDecls(stream)` where `stream.chacha.ChaCha20IETF = variants.ChaCha20IETF` and `variants` is a private `@import` | the tests of the imported file are not run (only the decls that are evaluated reach it) | import the file in a top-level `const` and `refAllDecls` it too (`crypto.gig` does) |
| `const n = lengthOf(@TypeOf(x));` used as a `comptime` argument | `unable to resolve comptime value` | `const n = comptime lengthOf(@TypeOf(x));` |
| a `unique` struct as the field of a `unique` struct | the field must be written `unique Hash`; the owner's `update` then rebuilds the owner with a struct literal | `.{ .o_key_pad = pad, .hash = ctx.hash.update(msg) }` |

The two rows marked "compiler finding" are the ones that look like compiler limitations; the others are
language rules that cost time. Minimal repros: the lines in the first column, in a `pub fn main`
(`comptime Sha256.hash("abc", .{})` needs `std.crypto.hash.sha2.Sha256` from this branch).
