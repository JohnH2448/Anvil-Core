# Out-of-context synthesis and implementation of the whole system (SystemTop):
# the core plus Crossbar, RAM, CLINT and UART.
# vivado -mode batch -nolog -nojournal -source Synthesis/Scripts/cpu.tcl [-tclargs [part] [period_ns]]
#
# Everything between the core and its memory is real logic and routing here:
# the bus, fetch port, RAM banks and peripherals are measured, not modeled.
# The only ports are clk, reset and the UART pins. No clocking primitives:
# clk is the OOC clock port (the board top, Synthesis/Board/ArtixTop.sv, adds
# the MMCM). The RAM image is Core/Frontend/Fetch/program.hex (SystemTop's
# default HEX_FILE), baked into the BRAM init.

source [file join [file dirname [file normalize [info script]]] common.tcl]
if {[llength $argv] > 2} {
    error {Usage: cpu.tcl [part] [period_ns]}
}
set cpu_part [expr {[llength $argv] >= 1 ? [lindex $argv 0] : $anvil_default_part}]
set cpu_period [expr {[llength $argv] >= 2 ? [lindex $argv 1] : 5.000}]
anvil_begin cpu
create_project -in_memory -part $cpu_part
read_verilog -sv [anvil_sources Core/Frontend/Fetch/*.sv Core/Frontend/Dispatch/*.sv Core/Frontend/Top.sv \
    Core/Backend/Execute/Integer/*.sv Core/Backend/Execute/Memory/*.sv Core/Backend/Execute/Serial/*.sv \
    Core/Backend/Support/IntegerFile.sv Core/Backend/Top.sv Core/Top.sv \
    Core/Peripherals/Crossbar.sv Core/Peripherals/RAM.sv Core/Peripherals/CLINT.sv Core/Peripherals/UART.sv \
    Core/Peripherals/ICache.sv Core/Peripherals/DCache.sv Core/Peripherals/CachedCrossbar.sv Core/Peripherals/ICacheStream.sv Core/Peripherals/DCacheStream.sv Core/Peripherals/PipelinedCrossbar.sv Core/Peripherals/ExternalMemory.sv \
    Core/SystemTop.sv]
set cpu_constraints "create_clock -name cpu_clk -period $cpu_period \[get_ports clk\]\n"
append cpu_constraints {
# External reset: synchronized outside; SystemTop registers it (reset FSM).
set_input_delay -clock cpu_clk -max 1.000 [get_ports reset]
set_input_delay -clock cpu_clk -min 1.000 [get_ports reset]
# UART pins are asynchronous: rx is synchronized inside the UART, tx is a flop.
set_false_path -from [get_ports uart_rx]
set_false_path -to [get_ports uart_tx]
}
anvil_constraints cpu $cpu_constraints
anvil_implement cpu SystemTop $cpu_part
