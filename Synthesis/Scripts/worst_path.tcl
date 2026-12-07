# Detailed breakdown of the single worst setup path in a routed checkpoint,
# followed by a one-line-per-path summary of the 20 worst endpoints.
# vivado -mode batch -nolog -nojournal -source Synthesis/Scripts/worst_path.tcl [-tclargs [flow|checkpoint]]
# flow is a Build subdirectory (backend, frontend, cpu, ...); default backend.
# The report goes to Synthesis/Reports/<flow>/worst_setup_path.rpt. Read-only analysis.

source [file join [file dirname [file normalize [info script]]] common.tcl]
if {[llength $argv] > 1} {
    error {Usage: worst_path.tcl [flow|checkpoint]}
}
set path_checkpoint [anvil_checkpoint [expr {[llength $argv] ? [lindex $argv 0] : "backend"}]]
set path_report [file join [anvil_report_dir [file tail [file dirname $path_checkpoint]]] worst_setup_path.rpt]
anvil_clean
open_checkpoint $path_checkpoint
if {[llength [get_timing_paths -delay_type max -max_paths 1]] == 0} {
    error "No constrained setup path found in $path_checkpoint"
}
# Query directly: -of_objects would ignore the detailed formatting options.
set path_text [report_timing -delay_type max -max_paths 1 -nworst 1 \
    -path_type full_clock_expanded -input_pins -return_string]
# Compact list of the 20 worst setup paths (one per endpoint), to see how
# spread out the failing logic is: slack, logic levels, start -> end.
proc anvil_short_name {name} {
    regsub {^core/} $name {} name
    regsub {^backend/} $name {be/} name
    regsub {^frontend/} $name {fe/} name
    regsub -all {\.(integer|memory|serial|floating)_lane\.lane} $name {} name
    regsub {_reg(\[[0-9]+\])*(/[A-Z]+)?$} $name {} name
    regsub {/[A-Z0-9]+$} $name {} name
    return $name
}
set summary_text "\nWorst 20 setup paths (one per endpoint)\n"
append summary_text [format "%-4s %8s %6s  %s\n" "#" "slack" "levels" "start -> end"]
set rank 0
foreach timing_path [get_timing_paths -delay_type max -max_paths 20 -nworst 1] {
    incr rank
    append summary_text [format "%-4d %8.3f %6d  %s -> %s\n" $rank \
        [get_property SLACK $timing_path] [get_property LOGIC_LEVELS $timing_path] \
        [anvil_short_name [get_property NAME [get_property STARTPOINT_PIN $timing_path]]] \
        [anvil_short_name [get_property NAME [get_property ENDPOINT_PIN $timing_path]]]]
}

# Full detail for the same 20 paths, in a separate file (read it directly
# rather than through the console).
set detail_report [file join [file dirname $path_report] worst_setup_paths_detail.rpt]
set detail_text [report_timing -delay_type max -max_paths 20 -nworst 1 \
    -path_type full -input_pins -return_string]

file mkdir [file dirname $path_report]
set detail_handle [open $detail_report w]
puts $detail_handle "Checkpoint: $path_checkpoint"
puts $detail_handle $detail_text
close $detail_handle
set path_handle [open $path_report w]
puts $path_handle "Checkpoint: $path_checkpoint"
puts $path_handle "Generated: [clock format [clock seconds]]"
puts $path_handle $path_text
puts $path_handle $summary_text
close $path_handle
puts $path_text
puts $summary_text
puts "Worst setup path written to $path_report (20-path detail: $detail_report)"
