# Basys 3 ML-DSA-65 (FIPS 204) hardware key

The FPGA generates an ML-DSA-65 key, keeps it, and signs with it. The host only ever gets
the public key and signatures, which it checks with this crate's `verify`. Every sign,
key rotation and wipe must be approved by pressing **btnC** (the center button; all LEDs
blink while waiting, 10 s timeout). The 7-segment display shows the key ID (first two
bytes of ρ), `----` without a key. LED 0 = key loaded, LED 1 = busy.

```
rtl/      the design (you edit this); start at rtl/files.f
sim/      testbench, flash model, Rust reference vectors
constr/   pin constraints
host/     host client (Rust, uses the mldsa crate)
tools/    build machinery and outputs - normally not touched
```

## Use (VS Code: Ctrl+Shift+P → Run Task → `fpga: ...`, or `make -C tools <target>`)

| target  | |
|---|---|
| `sim`   | Rust vectors, then xsim: pk and signature must match the library byte-for-byte |
| `bit`   | synthesize + implement (fails if timing isn't met) |
| `prog`  | load into the board over USB, until power-off |
| `flash` | write into the board's flash: the board starts it at every power-on (set jumper JP1 to QSPI once) |
| `map`   | print the program in the ROM: every pc, its instruction and its label |
| `run`   | demo: rotate → sign → verify → rotate (press btnC when asked) |

### Commands (from the top level of the repo)

```
make -C src/fpga/tools sim                                    # simulate, no board needed
make -C src/fpga/tools bit                                    # build the bitstream (~10 min)
make -C src/fpga/tools flash                                  # write it to the board's flash (once; JP1 = QSPI)
make -C src/fpga/tools prog                                   # or: load it only until power-off

make -C src/fpga/tools run                                    # full demo: rotate → sign → verify → rotate (btnC ×3)
cargo run --release --example hwkey -- info                   # is a key loaded?
cargo run --release --example hwkey -- rotate                 # new key, saved to flash (btnC)
cargo run --release --example hwkey -- pubkey pk.bin          # save the public key (1952 B)
cargo run --release --example hwkey -- sign "hello"           # sign on the board (btnC), verify on the PC
cargo run --release --example hwkey -- wipe                   # erase the key from board and flash (btnC)
```

The board's serial port is found automatically; `PORT=/dev/ttyUSBx` overrides it. If a
command times out, the board has lost its design (power-off without `flash`): run `prog` or
`flash` again.

## Key persistence

On rotate, the 32-byte seed ξ is written to the last 64 KB sector of the board's flash
together with a check value (SHAKE256(ξ), 16 bytes), then read back and compared. At
power-up the FPGA reads the record and, if the check matches, regenerates the same key from
ξ (KeyGen is deterministic). `wipe` erases the record. Re-flashing the design keeps the key.

**Trade-off:** the flash is a separate chip, so anyone with physical access to the board
(and a JTAG cable or a clip on the flash) can read ξ. The Artix-7 has no secret storage that
the design itself can use to encrypt it. Without `flash`ing the design, nothing changes:
the key still disappears at power-off.

## How to review the design

The files that decide whether the key is correct and safe start with `REVIEW:` and one of
two labels:

| label | question to ask | files |
|---|---|---|
| **CRYPTO** | does it compute ML-DSA exactly as FIPS 204 says? | `mldsa_algorithm.sv` (KeyGen, Sign), `mldsa_math.sv` (parameters, field math, Decompose), `engine_poly.sv`, `engine_decompose.sv`, `engine_hash.sv` (how each instruction is computed), `primitives.sv` (SHAKE, multiplier) |
| **KEY PROTECTION** | can a secret leave, or can the key be used or changed without the button? | `commands.sv`: power-up, the commands, the flash record. Every byte sent out is sent from here, using the `TX*` and `FL_WRITE` instructions in `engine_io.sv` |

The other files carry no label: `isa.sv` (instruction set, memory map with SECRET / public
marks), `sequencer.sv`, `engine.sv` (the two memories, shared by the units), `io.sv` (UART,
SPI, TRNG) and `top.sv` (pins, display).

Suggested order: `mldsa_algorithm.sv` next to FIPS 204, then `commands.sv` with the
SECRET / public marks in `isa.sv`, then the `engine_*.sv` unit of the instructions you want
to check: each unit starts with a table of what its instructions read and write. The
testbench compares keys and signatures byte-for-byte with the Rust library, which catches
most computation errors.

UART 1 Mbaud 8N1, every reply starts with a status byte (00 ok, 01 no key, 02 not approved,
03 bad command, 04 key generated but not saved to flash):

| cmd | payload | reply |
|---|---|---|
| `I` | | 01 if a key is loaded |
| `P` | | status, pkEncode (1952 B) |
| `R` | 32 B host entropy | status; new seed ξ = SHAKE256(TRNG ‖ entropy), saved to flash |
| `S` | μ (64 B) | status, sigEncode (3309 B) |
| `W` | | status; key erased from the FPGA and the flash |

`T`/`U`/`B` (keygen from a given seed, sign with a given rnd, re-run power-up) exist only in
the simulation build: `commands.sv` doesn't even emit them for the bitstream, so it has no
way to import or reveal key material.

Limitations (educational, like the library): the ring-oscillator TRNG is unvalidated (host
entropy is mixed in); no side-channel hardening; the flash copy of ξ is readable with
physical access; timing closure at 100 MHz is tight (`bit` takes ~10 min).
