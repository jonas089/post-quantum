For the time being this library is exclusively for personal learning purposes.
It MAY mature into an open source library but the gap between seemingly secure
implementations and production-ready, optimized ones is large. Treat this as an
educational resource ONLY! Revisit the [OFFICIAL spec](https://nvlpubs.nist.gov/nistpubs/FIPS/NIST.FIPS.204.pdf) when implementing yourself.

# Personal Notes
[ML-DSA](docs/ML-DSA.md)

# Implementations
> [!WARNING]
> These are educational implementations not meant for production use.
> For the time being all libraries lack FIPS validation.
> Important performance and wire optimizations may also be missing.
> Do not use in production!

[ML-DSA](src/mldsa/)


# FPGA Hardware Key Signing
```
make -C src/fpga/tools run                                    # full demo: rotate → sign → verify → rotate (btnC ×3)
cargo run --release --example hwkey -- info                   # is a key loaded?
cargo run --release --example hwkey -- rotate                 # new key (btnC)
cargo run --release --example hwkey -- pubkey pk.bin          # save the public key (1952 B)
cargo run --release --example hwkey -- sign "hello"           # sign with the board (btnC), then verify on the PC
make -C src/fpga/tools sim
```
## License

Copyright (c) 2026 Jonas Pauli. Source-available under the [PolyForm Noncommercial License 1.0.0](LICENSE.md): free for noncommercial use; commercial use requires a paid license from the copyright holder.
