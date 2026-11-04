# Multi-RP nested DFX pass 2 (main_pr_subdivide.tcl with several RPs): pr_nested_impl.tcl procs generalized from one
# RP to N sibling RPs under WRAPPER/CL.
# Source after pr_utils.tcl, pr_ddr_placement.tcl and pr_nested_impl.tcl. ::ML_RPS = list of RP cell paths.
if {![info exists ::ML_T0]} { set ::ML_T0 [clock seconds] }
# N-RP boundary sets exceed the 500-element list conversion limit (Common 17-736).
set_param tcl.collectionResultDisplayLimit 0
proc ml_log {args} { puts "PR: [expr {[clock seconds]-$::ML_T0}]s [join $args]"; flush stdout }
proc ml_paths {} { return $::ML_RPS }
proc ml_not_rp_filter {} { set f {}; foreach p [ml_paths] { lappend f "NAME !~ $p/*" }; return [join $f " && "] }
proc ml_in_rp {name} { foreach p [ml_paths] { if {[string match $p/* $name] || $name eq $p} { return 1 } }; return 0 }

proc ml_lock_static_lut_pins {} {
    set cells [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && REF_NAME =~ LUT* && STATUS != UNPLACED && NAME =~ WRAPPER/CL/* && [ml_not_rp_filter]"]
    pr_lock_lut_pins $cells static
}

proc ml_unplace_partial_macros {} {
    set unpl [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ WRAPPER/CL/* && [ml_not_rp_filter] && STATUS == UNPLACED"]
    set parents [dict create]
    foreach c $unpl {
        set pc [get_cells -quiet [get_property PARENT $c]]
        if {[llength $pc] && [get_property -quiet PRIMITIVE_LEVEL $pc] eq "MACRO"} { dict set parents [get_property NAME $pc] $pc }
    }
    set n 0
    dict for {name pc} $parents {
        set kids [get_cells -quiet -filter {STATUS != UNPLACED} "$name/*"]
        if {[llength $kids]} { set_property IS_BEL_FIXED 0 $kids; set_property IS_LOC_FIXED 0 $kids; unplace_cell $pc; incr n }
    }
    ml_log "unplaced static primitives=[llength $unpl], partially placed macros reset=$n"
}

# Lock placement of every static sibling along every RP's ancestor chain.
proc ml_lock_static_except_rps {} {
    set skip [dict create]
    set chain [dict create]
    foreach rp [ml_paths] {
        dict set skip $rp 1
        set p $rp
        while {$p ne "WRAPPER/CL"} { set p [file dirname $p]; dict set chain $p 1; dict set skip $p 1 }
    }
    set nh 0; set nl 0
    foreach a [dict keys $chain] {
        foreach c [get_cells -quiet "$a/*"] {
            if {[dict exists $skip [get_property NAME $c]]} { continue }
            if {[get_property IS_PRIMITIVE $c]} {
                if {[get_property STATUS $c] ne "UNPLACED"} { set_property IS_BEL_FIXED 1 $c; set_property IS_LOC_FIXED 1 $c; incr nl }
            } else { lock_design -level placement $c; incr nh }
        }
    }
    ml_log "static placement locked: hierarchies=$nh leaves=$nl"
}

# Route all RPs + their boundaries in one route_design (generalized pr_route_rp).
proc ml_route_rps {pbs} {
    set bnets {}
    foreach rp [ml_paths] { lappend bnets {*}[get_nets -quiet -of_objects [get_pins -quiet $rp/*]] }
    set bnets [get_nets -quiet [lsort -unique $bnets]]
    set bsig [filter -quiet $bnets {TYPE != GLOBAL_CLOCK}]
    set bclk [filter -quiet $bnets {TYPE == GLOBAL_CLOCK}]
    ml_log "boundary nets=[llength $bnets] signal=[llength $bsig] clock=[llength $bclk]"
    set fixed [filter -quiet $bnets {IS_ROUTE_FIXED}]
    if {[llength $fixed]} { set_property IS_ROUTE_FIXED 0 $fixed }
    if {[llength $bsig]} { route_design -unroute -nets $bsig }
    if {[llength $bclk]} { route_design -unroute -nets $bclk; update_clock_routing }
    set nf [ml_not_rp_filter]
    set xun [get_nets -quiet -hierarchical -top_net_of_hierarchical_group \
                 -filter "(ROUTE_STATUS == UNROUTED || ROUTE_STATUS == PARTIAL) && TYPE == SIGNAL && $nf"]
    set loads [get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects [concat $bnets $xun]] \
                   -filter "REF_NAME =~ LUT* && STATUS != UNPLACED && $nf"]
    pr_lock_lut_pins $loads boundary
    set st [get_nets -quiet -hierarchical -top_net_of_hierarchical_group \
                -filter "ROUTE_STATUS == ROUTED && IS_ROUTE_FIXED == 0 && $nf"]
    if {[llength $st]} { set_property IS_ROUTE_FIXED 1 $st }
    ml_log "fixed [llength $st] routed static nets; unrouted static signal nets=[llength $xun]"
    # Phase-15 Constraints 18-1000 on AWS shell nets (SH_ICAP icap_o, RL_MGT, clk_main_a0) and
    # GLOBAL_LOGIC0 "Invalid Programming for Sites" in shell slices: the CL constants are unrouted, so the
    # top GND/VCC nets are partial and the router reprogrammed shell sites. Re-lock every shell hierarchy
    # (everything outside WRAPPER/CL) at routing level right before routing.
    set shell_cells [filter -quiet [concat [get_cells -quiet *] [get_cells -quiet WRAPPER/*]] {NAME != WRAPPER && NAME != WRAPPER/CL && IS_PRIMITIVE == 0}]
    foreach c $shell_cells { lock_design -level routing $c }
    set shn [get_nets -quiet -hierarchical -top_net_of_hierarchical_group -filter {NAME !~ WRAPPER/CL/* && ROUTE_STATUS == ROUTED && IS_ROUTE_FIXED == 0}]
    if {[llength $shn]} { set_property IS_ROUTE_FIXED 1 $shn }
    ml_log "shell re-locked: hierarchies=[llength $shell_cells] ([get_property NAME $shell_cells]) extra fixed shell nets=[llength $shn]"
    foreach rp [ml_paths] pb $pbs {
        pr_release_rp_edge_gnd $rp $pb
        pr_const_rp_repair $rp $pb pre_route
    }
    # Release fixed static routes holding the site-pin node of a static load still to be routed
    # (multi-RP pr_release_load_holders; Route 35-341 -> 35-8).
    ml_release_load_holders
    if {[catch {route_design} e]} {
        ml_log "route_design failed, retry once: [string range $e 0 400]"
        set cn [get_nets -quiet -hierarchical -top_net_of_hierarchical_group -filter {ROUTE_STATUS == CONFLICTS && IS_ROUTE_FIXED == 0}]
        if {[llength $cn]} { route_design -unroute -nets $cn }
        foreach rp [ml_paths] pb $pbs { pr_const_rp_repair $rp $pb retry }
        route_design
    }
}

proc ml_releasable {nets} {
    set out {}
    foreach n $nets {
        set nm [get_property NAME $n]
        if {![string match WRAPPER/CL/* $nm] || [string match WRAPPER/CL/SH_DDR/* $nm] || [ml_in_rp $nm]} continue
        if {[get_property -quiet TYPE $n] in {GLOBAL_CLOCK POWER GROUND}} continue
        lappend out $n
    }
    return $out
}
# Multi-RP pr_release_load_holders (DFX overlay pr_load_holders.tcl): only nets whose leaf pins are all inside
# WRAPPER/CL (never shell or CL<->shell interface nets), not SH_DDR, not inside any RP, not clock/const.
proc ml_cl_internal_only {nets} {
    set out {}
    foreach n $nets {
        set ok 1
        foreach lp [get_pins -quiet -leaf -of_objects $n] {
            if {![string match WRAPPER/CL/* [get_property NAME $lp]]} { set ok 0; break }
        }
        if {$ok && [llength [get_ports -quiet -of_objects $n]]} { set ok 0 }
        if {$ok} { lappend out $n }
    }
    return $out
}
proc ml_release_load_holders {} {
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
    if {[llength $hold]} { set rel [ml_cl_internal_only [ml_releasable [get_nets -quiet [lsort -unique $hold]]]] }
    if {[llength $rel]} {
        set rel [get_nets -quiet $rel]
        set fx [filter -quiet $rel {IS_ROUTE_FIXED}]
        if {[llength $fx]} { set_property IS_ROUTE_FIXED 0 $fx }
        route_design -unroute -nets $rel
        set luts [get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects $rel -filter {DIRECTION == IN}] -filter "REF_NAME =~ LUT* && STATUS != UNPLACED && [ml_not_rp_filter]"]
        pr_lock_lut_pins $luts holder
    }
    ml_log "load-holder release: nets to route=[llength $un] load site pins=$npin holders=[llength [lsort -unique $hold]] released=[llength $rel] ([expr {[clock seconds]-$t0}]s)"
    return [llength $rel]
}
