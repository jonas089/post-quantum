# Non-project Vivado flow: rtl/*.v + constr/*.xdc -> build/top.bit
# Run via `make bit`. Args: <fpga source dir> <output dir>
set root [file normalize [lindex $argv 0]]
set out  [file normalize [lindex $argv 1]]
set part xc7a35tcpg236-1
set top  top
file mkdir $out

set pkgs [list $root/rtl/mldsa_math.sv $root/rtl/isa.sv $root/rtl/mldsa_algorithm.sv $root/rtl/commands.sv]  ;# packages first, in order
read_verilog -sv $pkgs
foreach f [lsort [glob $root/rtl/*.sv]] { if {[lsearch $pkgs $f] < 0} { read_verilog -sv $f } }
read_xdc     [glob $root/constr/*.xdc]

synth_design -top $top -part $part
opt_design
place_design   -directive ExtraTimingOpt
phys_opt_design -directive AggressiveExplore
route_design   -directive Explore
if {[get_property SLACK [get_timing_paths -max_paths 1 -setup]] < 0} {
    phys_opt_design -directive AggressiveExplore
}

report_utilization    -file $out/utilization.rpt
report_timing_summary -file $out/timing.rpt

set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
puts "Worst setup slack: $wns ns"
if {$wns < 0} { error "Timing not met (WNS = $wns ns), see $out/timing.rpt" }

write_bitstream -force $out/$top.bit
puts "Bitstream: $out/$top.bit"
