# RP input pins tied to a static constant: pass-2 route then ends in Constraints 18-1000 on AWS shell nets (the router
# re-programs GND tie-offs in shell slices; lane D pf3c_canon, MRP l2, AR moat8 on bpd io_update_bits_cfi_is_jalr).
# Give each such pin its own static LUT1 driver (INIT matches the constant) so no constant net crosses the partition
# boundary. Call on the standalone clean CL cell, before pr_subdivide. From lane D pr_depth.tcl.
proc pr_fix_const_rp_inputs {cell} {
    # One static LUT1 driver per pin (distinct nets), and the RP-side loads of those pins are unplaced so pass-2 place
    # re-packs them. Their pass-1 packing put LUT pairs on one shared pin (legal for a single GND net); with per-pin nets
    # that gives Route 35-557, with one shared driver net Constraints 18-1000 on it (trial D/pf3_const run1/run2).
    set c [get_cells $cell]
    set parent [get_property PARENT $c]
    set n 0; set loads {}
    foreach p [get_pins -quiet -of_objects $c -filter {DIRECTION == IN}] {
        set net [get_nets -quiet -of_objects $p]
        if {![llength $net]} continue
        set ty [get_property TYPE $net]
        if {$ty ni {GROUND POWER}} continue
        set ln [get_nets -quiet -boundary_type lower -of_objects $p]
        if {[llength $ln]} { lappend loads {*}[get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects $ln -filter {DIRECTION == IN}]] }
        set nm $parent/d_rp_const_drv_$n
        create_cell -reference LUT1 $nm
        set_property INIT [expr {$ty eq "GROUND" ? "2'h0" : "2'h3"}] [get_cells $nm]
        set_property DONT_TOUCH true [get_cells $nm]
        connect_net -hierarchical -net $net -objects [get_pins $nm/I0]
        disconnect_net -net $net -objects $p
        set nn [create_net ${nm}_net]
        connect_net -hierarchical -net $nn -objects [list $p [get_pins $nm/O]]
        incr n
    }
    set nu 0
    foreach lc [lsort -unique $loads] {
        set lc [get_cells $lc]
        if {[get_property STATUS $lc] eq "UNPLACED"} continue
        set tgt $lc
        set pc [get_cells -quiet [get_property PARENT $lc]]
        if {[llength $pc] && [get_property -quiet PRIMITIVE_LEVEL $pc] eq "MACRO"} { set tgt $pc }
        if {![catch {unplace_cell $tgt}]} { incr nu }
    }
    puts "PR: drove $n constant RP input pins of $cell from static LUT1s; unplaced $nu RP-side loads"
    return $n
}
