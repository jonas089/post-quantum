# Load a bitstream into the Basys 3 over USB-JTAG (volatile: lost on power-off).
# Usage: vivado -mode batch -source program.tcl -tclargs <file.bit>  (or `make prog`)
set bit [file normalize [lindex $argv 0]]

open_hw_manager
connect_hw_server -allow_non_jtag
set targets [get_hw_targets]
if {[llength $targets] == 0} {
    error "No JTAG target found. Is the board on, and is the Digilent udev rule installed?"
}
open_hw_target [lindex $targets 0]

set dev [lindex [get_hw_devices xc7a35t*] 0]
current_hw_device $dev
set_property PROGRAM.FILE $bit $dev
program_hw_devices $dev
puts "Programmed $dev with $bit"

close_hw_target
disconnect_hw_server
close_hw_manager
