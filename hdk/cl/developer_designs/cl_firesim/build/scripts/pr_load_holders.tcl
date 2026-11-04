# Release fixed static routes that hold the site-pin node of a static load still to be routed (Route 35-341 -> 35-8,
# e.g. clockBridge_clocks_0_enabled_reg_replica/D). Only nets entirely inside WRAPPER/CL are released; shell routing
# is never touched.
proc pr_cl_internal_only {nets} {
    set out {}
    foreach n $nets {
        set ok 1
        foreach lp [get_pins -quiet -leaf -of_objects $n] {
            if {![string match WRAPPER/CL/* [get_property NAME $lp]]} { set ok 0; break }
        }
        if {$ok} { foreach pt [get_ports -quiet -of_objects $n] { set ok 0; break } }
        if {$ok} { lappend out $n }
    }
    return $out
}
proc pr_release_load_holders {rp} {
    set t0 [clock seconds]
    set un [get_nets -quiet -hierarchical -top_net_of_hierarchical_group -filter {(ROUTE_STATUS == UNROUTED || ROUTE_STATUS == PARTIAL) && TYPE == SIGNAL}]
    set unames [dict create]
    foreach n $un { dict set unames [get_property NAME $n] 1 }
    set hold {}; set npin 0
    foreach lp [get_pins -quiet -leaf -of_objects $un -filter {DIRECTION == IN}] {
        foreach sp [get_site_pins -quiet -of_objects $lp] {
            incr npin
            foreach h [get_nets -quiet -of_objects [get_nodes -quiet -of_objects $sp]] {
                if {![dict exists $unames [get_property NAME $h]]} { lappend hold $h }
            }
        }
    }
    set rel {}
    if {[llength $hold]} { set rel [pr_cl_internal_only [pr_releasable [get_nets -quiet [lsort -unique $hold]] $rp {} 0]] }
    if {[llength $rel]} {
        set fx [filter -quiet $rel {IS_ROUTE_FIXED}]
        if {[llength $fx]} { set_property IS_ROUTE_FIXED 0 $fx }
        route_design -unroute -nets $rel
        set luts [get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects $rel -filter {DIRECTION == IN}] -filter "REF_NAME =~ LUT* && STATUS != UNPLACED && NAME !~ $rp/*"]
        pr_lock_lut_pins $luts holder
    }
    puts "PR: load-holder release: nets to route=[llength $un] load site pins=$npin holders=[llength [lsort -unique $hold]] released=[llength $rel] ([expr {[clock seconds]-$t0}]s)"
    return [llength $rel]
}

# Static nets on INT tiles in a band of $w tiles around the RP box (nets entering the box excluded): unfix (keep routed)
# so the router may move them. For a retry when a boundary pin at the RP edge is unreachable (Route 35-534/35-8:
# boundary drivers at the edge with fixed static routes just outside it). CL-internal nets only.
proc pr_unfix_edge_static {rp pblock {w 4}} {
    set t0 [clock seconds]
    set box [pr_rp_area $pblock]
    set names {}
    if {[lindex $box 0] eq "S"} {
        # Non-rectangular RP: INT tiles within $w of the footprint, outside it.
        set fp [lindex $box 1]
        foreach k [dict keys $fp] {
            lassign [split $k ,] x y
            for {set dx -$w} {$dx <= $w} {incr dx} { for {set dy -$w} {$dy <= $w} {incr dy} {
                if {![dict exists $fp "[expr {$x+$dx}],[expr {$y+$dy}]"]} { lappend names INT_X[expr {$x+$dx}]Y[expr {$y+$dy}] }
            } }
        }
        set names [lsort -unique $names]
    } else {
    lassign $box x0 x1 y0 y1
    for {set y [expr {$y0 - $w}]} {$y <= $y1 + $w} {incr y} {
        for {set x [expr {$x0 - $w}]} {$x <= $x1 + $w} {incr x} {
            if {$x >= $x0 && $x <= $x1 && $y >= $y0 && $y <= $y1} continue
            lappend names INT_X${x}Y${y}
        }
    }
    }
    set tiles [get_tiles -quiet $names]
    set nets [pr_cl_internal_only [pr_releasable [get_nets -quiet -of_objects [get_nodes -quiet -of_objects $tiles]] $rp $box 1]]
    set fx [filter -quiet $nets {IS_ROUTE_FIXED}]
    if {[llength $fx]} {
        set_property IS_ROUTE_FIXED 0 $fx
        set luts [get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects $fx -filter {DIRECTION == IN}] -filter "REF_NAME =~ LUT* && STATUS != UNPLACED && NAME !~ $rp/*"]
        pr_lock_lut_pins $luts edge
    }
    puts "PR: edge unfix: band $w INT tiles=[llength $tiles] static nets unfixed=[llength $fx] ([expr {[clock seconds]-$t0}]s)"
    return [llength $fx]
}
