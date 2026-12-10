# START HERE. Every source file of the design, in compile order. tools/build.tcl (make bit)
# and tools/Makefile (make sim) both read this list, and nothing else.
#
# Two entry points:
#   hardware  top.sv: the top module (synth_design -top top). Everything else sits inside it.
#   program   commands.sv build_program(): writes the ROM. Line 0 = jmp(BOOT), and pc starts
#             at 0 (sequencer.sv), so BOOT runs at every power-on, then MAIN waits for commands.
#             `make map` prints the whole program: every pc, its instruction and its label.
#
# Packages first: each one uses the ones above it. They define things; they build no hardware.
mldsa_math.sv         # ML-DSA-65 parameters and arithmetic mod q
isa.sv                # instruction set, memory map (B_* byte addresses, slots), the helpers
mldsa_algorithm.sv    # keygen(), sign(): the ML-DSA programs
commands.sv           # build_program(): line 0, BOOT, MAIN, the host commands

# Modules: the hardware.
top.sv                # HARDWARE ENTRY POINT: pins, button, LEDs, display
sequencer.sv          #   pc, ROM, control instructions (jmp, call, loops, ...)
engine.sv             #   the two memories (bmem, poly RAM) and the 4 units below
engine_poly.sv        #     P_*: polynomial math, NTT
engine_decompose.sv   #     CHK_*, P_MAKEHINT, H_W1
engine_hash.sv        #     H_*, SAMPLE_*
engine_io.sv          #     RX, TX*, FL_*, BYTES_*
primitives.sv         #   shake, modmul, poly_ram
io.sv                 #   uart_rx, uart_tx, spi_flash, trng
