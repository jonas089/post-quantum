# Write a bitstream into the Basys 3 configuration flash, so the board starts the design by
# itself at power-on (set jumper JP1 to QSPI). Only the sectors the bitstream occupies are
# erased: the key record in the last 64 KB sector is kept.
# Usage: vivado -mode batch -source flash.tcl -tclargs <file.bit> <out dir>  (or `make flash`)
set bit [file normalize [lindex $argv 0]]
set out [file normalize [lindex $argv 1]]
set mcs $out/top.mcs

write_cfgmem -force -format mcs -size 4 -interface SPIx4 -loadbit "up 0x0 $bit" -file $mcs

open_hw_manager
connect_hw_server -allow_non_jtag
set targets [get_hw_targets]
if {[llength $targets] == 0} {
    error "No JTAG target found. Is the board on, and is the Digilent udev rule installed?"
}
open_hw_target [lindex $targets 0]
set dev [lindex [get_hw_devices xc7a35t*] 0]
current_hw_device $dev

# Basys 3 boards were built with different 32 Mbit flash chips; try the known ones.
set ok 0
foreach part {mx25l3273f-spi-x1_x2_x4 s25fl032p-spi-x1_x2_x4 mx25l3233f-spi-x1_x2_x4 n25q32-3.3v-spi-x1_x2_x4 is25lp032d-spi-x1_x2_x4} {
    set parts [get_cfgmem_parts -quiet $part]
    if {[llength $parts] == 0} continue
    puts "Trying flash part $part"
    set mem [create_hw_cfgmem -hw_device $dev [lindex $parts 0]]
    set_property PROGRAM.FILES          [list $mcs] $mem
    set_property PROGRAM.ADDRESS_RANGE  {use_file}  $mem
    set_property PROGRAM.BLANK_CHECK    0 $mem
    set_property PROGRAM.ERASE          1 $mem
    set_property PROGRAM.CFG_PROGRAM    1 $mem
    set_property PROGRAM.VERIFY         1 $mem
    # load the helper design that gives JTAG access to the flash
    set_property PROGRAM.FILE {} $dev
    create_hw_bitstream -hw_device $dev [get_property PROGRAM.HW_CFGMEM_BITFILE $dev]
    program_hw_devices $dev
    if {[catch {program_hw_cfgmem -hw_cfgmem $mem} err] == 0} {
        puts "Flash programmed ($part)"
        set ok 1
        break
    }
    puts "  $part did not work: $err"
    delete_hw_cfgmem $mem
}
if {!$ok} { error "Could not program the flash with any known part" }

# start the design from flash (needs JP1 = QSPI; with JP1 = JTAG the FPGA stays empty)
if {[catch {boot_hw_device $dev}]} {
    puts "Flash written, but the FPGA did not start from it: set jumper JP1 to QSPI and power-cycle"
} else {
    puts "Booted from flash"
}

close_hw_target
disconnect_hw_server
close_hw_manager
