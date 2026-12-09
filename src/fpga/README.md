# Basys 3 ML-DSA-65 (FIPS 204) hardware key

The FPGA generates and stores an ML-DSA-65 secret key and signs with it. The key never
leaves the chip: the host only gets the public key and signatures, which it checks with
this crate's `verify`. Every sign and every key rotation must be approved by pressing
**btnC** (LEDs blink while waiting, 10 s timeout). The 7-segment display shows the key ID
(first two bytes of ρ).

```
rtl/      the design (you edit this)
sim/      testbench + Rust reference vectors
constr/   pin constraints
host/     host client (Rust, uses the mldsa crate)
tools/    build machinery and outputs - normally not touched
```

## Use (VS Code: Ctrl+Shift+P → Run Task → `fpga: ...`, or `make -C tools <target>`)

| target | |
|---|---|
| `sim`  | Rust vectors, then xsim: pk and signature must match the library byte-for-byte |
| `bit`  | synthesize + implement (fails if timing isn't met) |
| `prog` | load into the board over USB (volatile: lost on power-off, and so is the key) |
| `run`  | demo: rotate → sign → verify → rotate (press btnC when asked) |

Host commands: `cargo run --release --example hwkey -- [demo|info|rotate|pubkey [file]|sign <msg>]`

## Design

`hwkey.v` is a small microcoded sequencer; its `prog()` table is the ML-DSA algorithm
(keygen with Power2Round, sign with all four rejection checks and hints) written as engine
ops. `mldsa_engine.v` executes one op at a time: NTT/INTT, pointwise mul/add, samplers
(RejNTTPoly, RejBoundedPoly, ExpandMask, SampleInBall), Decompose checks, w1Encode,
MakeHint and the FIPS 204 bit packing, over a 64-slot polynomial RAM, using `shake.v`
(Keccak, 1 round/clock) and `modmul.v`. Keys and signatures on the wire are the standard
FIPS 204 encodings, identical to `PublicKey::to_bytes` / `Signature::to_bytes`.

UART 1 Mbaud 8N1, every reply starts with a status byte (00 ok, 01 no key, 02 not approved, 03 bad command):

| cmd | payload | reply |
|---|---|---|
| `I` | | 01 if a key is loaded |
| `P` | | status, pkEncode (1952 B) |
| `R` | 32 B host entropy | status; new seed = SHAKE256(TRNG ‖ entropy) |
| `S` | μ (64 B) | status, sigEncode (3309 B) |

`T`/`U` (keygen from a given seed, sign with given rnd) exist only in the simulation build
(`TEST_MODE`), so the bitstream has no way to import or reveal key material.

Limitations (educational, like the library): the key is in on-chip RAM only, so power-off or reprogramming destroys it; the ring-oscillator
TRNG is unvalidated (host entropy is mixed in); no side-channel hardening; timing
closure at 100 MHz is tight (`bit` takes ~9 min with the physical-optimization passes).
