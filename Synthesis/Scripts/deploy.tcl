# Full-chip build of the Colorlight i9+ board top (Synthesis/Board/ArtixTop.sv):
# synthesis, implementation and bitstream, core at 100 MHz (MMCM from the
# 25 MHz oscillator).
# vivado -mode batch -nolog -nojournal -source Synthesis/Scripts/deploy.tcl -tclargs <tx_pin> <rx_pin> [part]
#   tx_pin / rx_pin   header pins wired to the USB-UART adapter (adapter RX <- tx_pin)
#   part              default xc7a50tfgg484-1 (check the speed grade on the chip)
#
# The program image is Core/Frontend/Fetch/program.hex (SystemTop's default
# HEX_FILE), baked into the RAM's BRAM init: run `make -C Software` first.
# Outputs: Synthesis/Build/deploy/ArtixTop.bit (SRAM load) and ArtixTop.bin
# (SPI flash), reports in Synthesis/Reports/deploy.

source [file join [file dirname [file normalize [info script]]] common.tcl]
if {[llength $argv] < 2 || [llength $argv] > 3} {
    error {Usage: deploy.tcl <tx_pin> <rx_pin> [part]}
}
set deploy_tx [lindex $argv 0]
set deploy_rx [lindex $argv 1]
set deploy_part [expr {[llength $argv] == 3 ? [lindex $argv 2] : "xc7a50tfgg484-1"}]

anvil_begin deploy
set build [anvil_build_dir deploy]
set reports [anvil_report_dir deploy]
if {![file isfile Core/Frontend/Fetch/program.hex]} {
    error "Core/Frontend/Fetch/program.hex not found: run make -C Software first"
}

create_project -in_memory -part $deploy_part
read_verilog -sv [anvil_sources Core/Frontend/Fetch/*.sv Core/Frontend/Dispatch/*.sv Core/Frontend/Top.sv \
    Core/Backend/Execute/Integer/*.sv Core/Backend/Execute/Memory/*.sv Core/Backend/Execute/Serial/*.sv \
    Core/Backend/Support/IntegerFile.sv Core/Backend/Top.sv Core/Top.sv \
    Core/Peripherals/Crossbar.sv Core/Peripherals/RAM.sv Core/Peripherals/CLINT.sv Core/Peripherals/UART.sv \
    Core/Peripherals/ICache.sv Core/Peripherals/DCache.sv Core/Peripherals/CachedCrossbar.sv Core/Peripherals/ICacheStream.sv Core/Peripherals/DCacheStream.sv Core/Peripherals/PipelinedCrossbar.sv Core/Peripherals/ExternalMemory.sv \
    Core/SystemTop.sv Synthesis/Board/ArtixTop.sv]

# I/O standard is assumed LVCMOS33 (the board page does not state bank
# voltages); change here if your header bank differs.
anvil_constraints deploy "
# 25 MHz oscillator on K4. The MMCM's 100 MHz output clock is derived automatically.
set_property PACKAGE_PIN K4 \[get_ports clk_25\]
set_property IOSTANDARD LVCMOS33 \[get_ports clk_25\]
create_clock -name clk_25 -period 40.000 \[get_ports clk_25\]

# UART: asynchronous to the core clock (rx is synchronized in the UART).
set_property PACKAGE_PIN $deploy_tx \[get_ports uart_tx\]
set_property PACKAGE_PIN $deploy_rx \[get_ports uart_rx\]
set_property IOSTANDARD LVCMOS33 \[get_ports {uart_tx uart_rx}\]
set_property PULLUP TRUE \[get_ports uart_rx\]
set_false_path -from \[get_ports uart_rx\]
set_false_path -to \[get_ports uart_tx\]

# Configuration: 3.3 V bank 0, quad SPI flash boot, compressed image.
set_property CFGBVS VCCO \[current_design\]
set_property CONFIG_VOLTAGE 3.3 \[current_design\]
set_property CONFIG_MODE SPIx4 \[current_design\]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 \[current_design\]
set_property BITSTREAM.CONFIG.CONFIGRATE 33 \[current_design\]
set_property BITSTREAM.GENERAL.COMPRESS TRUE \[current_design\]
"

synth_design -top ArtixTop -part $deploy_part -directive Default
write_checkpoint -force [file join $build deploy_synth.dcp]
opt_design
place_design
phys_opt_design
route_design
write_checkpoint -force [file join $build deploy_routed.dcp]
anvil_final_reports $reports
report_clocks -file [file join $reports clocks.rpt]

# Refuse to write a bitstream that misses timing.
set worst [get_timing_paths -delay_type max -max_paths 1]
if {[llength $worst] && [get_property SLACK $worst] < 0} {
    error "Timing not met (WNS [get_property SLACK $worst] ns); see $reports/timing_summary.rpt"
}
write_bitstream -force -bin_file [file join $build ArtixTop.bit]
puts "Bitstream: [file join $build ArtixTop.bit] (and ArtixTop.bin)"
puts "Reports: $reports"
