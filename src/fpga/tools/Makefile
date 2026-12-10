# Basys 3 flow. Vivado is used headless (batch mode) only.
# Run from here (`make -C tools <target>`) or via the VS Code tasks.
#   sim    reference vectors from the Rust library, then xsim on sim/tb_top.v
#   bit    synthesize + implement -> build/top.bit
#   prog   load build/top.bit into the board over JTAG (until power-off)
#   flash  write build/top.bit into the board's flash: starts at power-on (JP1 = QSPI)
#   run    host demo against the board (host/hwkey.rs), ARGS="sign hello" etc.
#   map    print the program in the ROM: every pc, its instruction and label -> build/program_map.txt
#   all    sim -> bit -> prog -> run
# The source files and their order: rtl/files.f

SRC    := $(abspath ..)
REPO   := $(abspath ../../..)
FILES  := $(SRC)/rtl/files.f
RTL_SV := $(addprefix $(SRC)/rtl/,$(shell sed 's/\#.*//' $(FILES)))
TB     := $(wildcard $(SRC)/sim/*.v) $(SRC)/sim/tb_top.sv
MAP    := $(SRC)/sim/program_map.sv
XDC    := $(wildcard $(SRC)/constr/*.xdc)
TOOLS  := $(abspath .)
BUILD  := $(TOOLS)/build
BIT    := $(BUILD)/top.bit
SHELL  := /bin/bash
.SHELLFLAGS := -o pipefail -c
VIVADO := vivado -mode batch -notrace -nojournal

.PHONY: all sim bit prog flash run map clean
all: sim bit prog run

sim: $(FILES) $(RTL_SV) $(TB)
	@mkdir -p $(BUILD)/sim
	cd $(REPO) && cargo run -q --release --example fpga_vectors -- $(BUILD)/sim/vectors
	cd $(BUILD)/sim && xvlog --nolog -d SIM $(filter %.v,$(TB)) | { grep -E '^(ERROR|WARNING: \[VRFC)' || true; }
	cd $(BUILD)/sim && xvlog --nolog -sv -d SIM $(RTL_SV) $(filter %.sv,$(TB)) | { grep -E '^(ERROR|WARNING: \[VRFC)' || true; }
	cd $(BUILD)/sim && xelab --nolog --timescale 1ns/1ps -debug typical tb_top -s tb | { grep -E '^ERROR' || true; }
	cd $(BUILD)/sim && xsim --nolog tb -R | grep -vE '^(\*\*\*\*|  \*\*|INFO|Time resolution|source|#|run -all|exit|$$)' | tee sim.out
	@grep -q "ALL TESTS PASSED" $(BUILD)/sim/sim.out
	@echo "Waveform: $(BUILD)/sim/tb_top.vcd"

bit: $(BIT)
$(BIT): $(FILES) $(RTL_SV) $(XDC) build.tcl
	@mkdir -p $(BUILD)
	cd $(BUILD) && rm -f top.bit && $(VIVADO) -log vivado.log -source $(TOOLS)/build.tcl -tclargs $(SRC) $(BUILD) \
		| grep -E '^(ERROR|CRITICAL|Worst|Bitstream:)'

prog: $(BIT)
	cd $(BUILD) && $(VIVADO) -log program.log -source $(TOOLS)/program.tcl -tclargs $(BIT) \
		| grep -E '^(ERROR|Programmed)'

flash: $(BIT)
	cd $(BUILD) && $(VIVADO) -log flash.log -source $(TOOLS)/flash.tcl -tclargs $(BIT) $(BUILD) \
		| grep -E '^(ERROR|Trying|Flash|  [a-z0-9]|Booted)'

map: $(FILES) $(RTL_SV) $(MAP)
	@mkdir -p $(BUILD)/map
	cd $(BUILD)/map && xvlog --nolog -sv -d SIM $(RTL_SV) $(MAP) | { grep -E '^ERROR' || true; }
	cd $(BUILD)/map && xelab --nolog program_map -s map | { grep -E '^ERROR' || true; }
	cd $(BUILD)/map && xsim --nolog map -R | grep -E '^(PROGRAM|[A-Z_]+:$$|  +[0-9])' > $(BUILD)/program_map.txt
	@cat $(BUILD)/program_map.txt

run:
	cd $(REPO) && cargo run -q --release --example hwkey -- $(ARGS)

clean:
	rm -rf $(BUILD)
