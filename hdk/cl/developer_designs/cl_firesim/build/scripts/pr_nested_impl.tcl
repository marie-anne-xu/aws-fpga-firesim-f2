# Base pass 2 helpers (main_pr_subdivide.tcl): subdivide from the placed pass-1 CL, freeze all
# static logic, and place/route only the RP and its boundary. RP paths must not contain globs.

# Pass-1 CL cell without pblocks and with GND/VCC unrouted (static constants through the
# RP region are illegal, 18-5228). Call with the routed pass 1 open; closes it.
proc pr_write_clean_cl_cell {cell_dcp clean_dcp} {
    write_checkpoint -force -cell WRAPPER/CL $cell_dcp
    close_design
    open_checkpoint $cell_dcp
    # The CL XDCs re-create the floorplan after subdivision.
    if {[llength [get_pblocks -quiet]]} { delete_pblocks [get_pblocks] }
    set rxtx [get_cells -quiet -hierarchical -filter {REF_NAME == RXTX_BITSLICE}]
    puts "PR: CL cell RXTX bitslices=[llength $rxtx] placed=[llength [filter -quiet $rxtx {STATUS != UNPLACED}]]"
    set pg [get_nets -quiet -hierarchical -filter {TYPE == POWER || TYPE == GROUND}]
    set fixed [filter -quiet $pg {IS_ROUTE_FIXED}]
    if {[llength $fixed]} { set_property IS_ROUTE_FIXED 0 $fixed }
    if {[llength $pg]} { route_design -unroute -nets $pg }
    set left [get_nets -quiet -hierarchical -filter {(TYPE == POWER || TYPE == GROUND) && ROUTE_STATUS != UNROUTED}]
    puts "PR: CL cell constant nets=[llength $pg] unrouted; still routed=[llength $left]"
    if {[llength $left]} { error "PR: [llength $left] constant nets remain routed in the CL cell checkpoint" }
    write_checkpoint -force $clean_dcp
    close_design
}

# RP i of several gets pblock_pr_region_<i> (pass 1 reserved pblock_rp_seed_<i>).
proc pr_make_rp_pblock {rp region {idx 0}} {
    foreach rng $region {
        foreach grp [get_pblocks -quiet pblock_CL_SLR*] { resize_pblock $grp -remove $rng }
    }
    foreach old [list pblock_rp_seed_$idx pblock_pr_region_$idx] {
        if {[llength [get_pblocks -quiet $old]]} { delete_pblocks [get_pblocks $old] }
    }
    # Parent is ROOT (HDPR-2). EXCLUDE_PLACEMENT and CONTAIN_ROUTING are required.
    # RESET_AFTER_RECONFIG is not supported on this device (HDPR-32).
    set pb [create_pblock pblock_pr_region_$idx]
    foreach rng $region { resize_pblock $pb -add $rng }
    set_property SNAPPING_MODE ON       $pb
    set_property EXCLUDE_PLACEMENT true $pb
    set_property CONTAIN_ROUTING true   $pb
    add_cells_to_pblock $pb [get_cells $rp] -clear_locs
    puts "PR: pblock_pr_region_$idx = $region"
    return $pb
}

# Shrink the RP pblock to site ranges $ky INT rows / $kx INT columns inside pass 1's reservation, so the RP edge no
# longer abuts static cells: static loads one row outside a reservation-sized RP were reachable only through
# edge-crossing INT nodes, illegal under CONTAIN_ROUTING (Route 35-534 on boundary nets).
# The reservation is static-empty, so the ring stays free for PartPin and static routes. Rebuilt from the snapped
# DERIVED_RANGES when snapping trims it (otherwise the placer uses GRID_RANGES: HDPR-29).
# Non-rectangular RP regions (several CLOCKREGION rectangles from pr_derive_region.tcl). ::PR_RP_SHAPE(<pblock>) holds
# the INT-tile footprint of a non-rectangular moated RP pblock; procs that use the RP's INT box use it instead.
# Clock regions of a pblock whose GRID_RANGES are all CLOCKREGION ranges, else {}.
proc pr_region_crs {pblock} {
    set crs {}
    foreach r [get_property GRID_RANGES [get_pblocks $pblock]] {
        if {![regexp {^CLOCKREGION_X(\d+)Y(\d+):CLOCKREGION_X(\d+)Y(\d+)$} $r -> a b c d]} { return {} }
        for {set x [expr {min($a,$c)}]} {$x <= max($a,$c)} {incr x} { for {set y [expr {min($b,$d)}]} {$y <= max($b,$d)} {incr y} { lappend crs X${x}Y${y} } }
    }
    return [lsort -unique $crs]
}
# 1 if the pblock is a CLOCKREGION union that is not a rectangle.
proc pr_region_nonrect {pblock} {
    set crs [pr_region_crs $pblock]
    if {[llength $crs] < 3} { return 0 }
    set xs {}; set ys {}
    foreach cr $crs { regexp {X(\d+)Y(\d+)} $cr -> x y; lappend xs $x; lappend ys $y }
    set n [expr {([tcl::mathfunc::max {*}$xs]-[tcl::mathfunc::min {*}$xs]+1) * ([tcl::mathfunc::max {*}$ys]-[tcl::mathfunc::min {*}$ys]+1)}]
    return [expr {$n != [llength $crs]}]
}
# INT-tile footprint of a pblock: dict "x,y" (CLE tile X/Y = INT X/Y; BRAM/DSP tiles span 5 INT rows).
proc pr_pblock_tiles {pblock} {
    set fp [dict create]
    foreach s [get_sites -quiet -of_objects [get_pblocks $pblock] -filter {SITE_TYPE =~ SLICE* || NAME =~ RAMB36_* || NAME =~ DSP48E2_*}] {
        if {![regexp {_X(\d+)Y(\d+)$} [get_property NAME [get_tiles -of_objects $s]] -> tx ty]} continue
        set th [expr {[string match SLICE* [get_property NAME $s]] ? 0 : 4}]
        for {set y $ty} {$y <= $ty + $th} {incr y} { dict set fp "$tx,$y" 1 }
    }
    return $fp
}
# Site coordinates {x y ...} of one site type -> ranges (column runs; equal runs in consecutive columns merged).
proc pr_sites_to_ranges {pfx xy} {
    set cols [dict create]
    foreach {x y} $xy { dict lappend cols $x $y }
    set rects {}
    foreach x [lsort -integer [dict keys $cols]] {
        set ys [lsort -integer -unique [dict get $cols $x]]
        set runs {}; set y0 [lindex $ys 0]; set yp $y0
        foreach y [lrange $ys 1 end] { if {$y != $yp + 1} { lappend runs [list $y0 $yp]; set y0 $y }; set yp $y }
        lappend runs [list $y0 $yp]
        foreach r $runs {
            lassign $r a b; set merged 0
            for {set i 0} {$i < [llength $rects]} {incr i} {
                lassign [lindex $rects $i] rx0 rx1 ry0 ry1
                if {$ry0 == $a && $ry1 == $b && $rx1 == $x - 1} { lset rects $i [list $rx0 $x $a $b]; set merged 1; break }
            }
            if {!$merged} { lappend rects [list $x $x $a $b] }
        }
    }
    set out {}
    foreach r $rects { lassign $r x0 x1 y0 y1; lappend out ${pfx}_X${x0}Y${y0}:${pfx}_X${x1}Y${y1} }
    return $out
}
proc pr_moat_rp_pblock {rp pblock {ky 5} {kx 2}} {
    if {[pr_region_nonrect $pblock]} { return [pr_moat_rp_pblock_shape $rp $pblock $ky $kx] }
    lassign [pr_rp_int_box $pblock] x0 x1 y0 y1
    set ix0 [expr {$x0 + $kx}]; set ix1 [expr {$x1 - $kx}]; set iy0 [expr {$y0 + $ky}]; set iy1 [expr {$y1 - $ky}]
    set ranges {}
    foreach {pfx filt} {SLICE {SITE_TYPE =~ SLICE*} RAMB36 {NAME =~ RAMB36_*} RAMB18 {NAME =~ RAMB18_*} DSP48E2 {NAME =~ DSP48E2_*}} {
        set xs {}; set ys {}
        # BRAM/DSP tiles span 5 INT rows from their base row
        set th [expr {$pfx eq "SLICE" ? 0 : 4}]
        foreach s [get_sites -quiet -of_objects [get_pblocks $pblock] -filter $filt] {
            if {![regexp {_X(\d+)Y(\d+)$} [get_property NAME [get_tiles -of_objects $s]] -> tx ty]} continue
            if {$tx < $ix0 || $tx > $ix1 || $ty < $iy0 || $ty + $th > $iy1} continue
            regexp {_X(\d+)Y(\d+)$} [get_property NAME $s] -> sx sy
            lappend xs $sx; lappend ys $sy
        }
        if {![llength $xs]} continue
        lappend ranges "${pfx}_X[tcl::mathfunc::min {*}$xs]Y[tcl::mathfunc::min {*}$ys]:${pfx}_X[tcl::mathfunc::max {*}$xs]Y[tcl::mathfunc::max {*}$ys]"
    }
    puts "PR: RP moat $ky rows / $kx cols inside INT X$x0..$x1 Y$y0..$y1"
    set idx 0; regexp {_(\d+)$} $pblock -> idx
    set pb [pr_make_rp_pblock $rp $ranges $idx]
    set der {}
    foreach r [get_property DERIVED_RANGES $pb] { if {![string match HARD_SYNC_* $r] && ![string match LAGUNA_* $r]} { lappend der $r } }
    if {[lsort $der] ne [lsort [get_property GRID_RANGES $pb]]} { set pb [pr_make_rp_pblock $rp $der $idx] }
    set nst [get_cells -quiet -of_objects [get_sites -of_objects $pb] -filter "NAME !~ $rp/*"]
    if {[llength $nst]} { error "PR: [llength $nst] static cells inside the moated RP pblock" }
    pr_unplace_rp_carry $rp
    return $pb
}

# Non-rectangular moat: keep a site only if every INT tile within $kx columns / $ky rows of it is in the reserved
# region's footprint (an erosion of the shape, so concave corners get the moat too).
proc pr_moat_rp_pblock_shape {rp pblock ky kx} {
    set fp [pr_pblock_tiles $pblock]
    set ranges {}
    foreach {pfx filt} {SLICE {SITE_TYPE =~ SLICE*} RAMB36 {NAME =~ RAMB36_*} RAMB18 {NAME =~ RAMB18_*} DSP48E2 {NAME =~ DSP48E2_*}} {
        set th [expr {$pfx eq "SLICE" ? 0 : 4}]
        set xy {}
        foreach s [get_sites -quiet -of_objects [get_pblocks $pblock] -filter $filt] {
            if {![regexp {_X(\d+)Y(\d+)$} [get_property NAME [get_tiles -of_objects $s]] -> tx ty]} continue
            set ok 1
            for {set x [expr {$tx-$kx}]} {$x <= $tx+$kx && $ok} {incr x} {
                for {set y [expr {$ty-$ky}]} {$y <= $ty+$th+$ky} {incr y} { if {![dict exists $fp "$x,$y"]} { set ok 0; break } }
            }
            if {!$ok} continue
            regexp {_X(\d+)Y(\d+)$} [get_property NAME $s] -> sx sy
            lappend xy $sx $sy
        }
        if {[llength $xy]} { lappend ranges {*}[pr_sites_to_ranges $pfx $xy] }
    }
    puts "PR: RP moat $ky rows / $kx cols inside non-rectangular region [get_property GRID_RANGES [get_pblocks $pblock]] ([llength $ranges] ranges)"
    set idx 0; regexp {_(\d+)$} $pblock -> idx
    set pb [pr_make_rp_pblock $rp $ranges $idx]
    set der {}
    foreach r [get_property DERIVED_RANGES $pb] { if {![string match HARD_SYNC_* $r] && ![string match LAGUNA_* $r]} { lappend der $r } }
    if {[lsort $der] ne [lsort [get_property GRID_RANGES $pb]]} { set pb [pr_make_rp_pblock $rp $der $idx] }
    set nst [get_cells -quiet -of_objects [get_sites -of_objects $pb] -filter "NAME !~ $rp/*"]
    if {[llength $nst]} { error "PR: [llength $nst] static cells inside the moated RP pblock" }
    set ::PR_RP_SHAPE([get_property NAME $pb]) [pr_pblock_tiles $pb]
    puts "PR: [get_property NAME $pb] non-rectangular footprint: [dict size $::PR_RP_SHAPE([get_property NAME $pb])] INT tiles"
    pr_unplace_rp_carry $rp
    return $pb
}

# Unplace every RP CARRY8 with its slice-mates. Carry cascades cut by a new RP edge keep their in-pblock members'
# pass-1 placement, and the CARRY shape pulls the rest one row outside the pblock (HDPR-29 / Shape Builder 18-150).
proc pr_unplace_rp_carry {rp} {
    set carry [get_cells -quiet -hierarchical -filter "REF_NAME == CARRY8 && STATUS != UNPLACED && NAME =~ $rp/*"]
    set cells [filter -quiet [get_cells -quiet -of_objects [get_sites -quiet -of_objects $carry]] "NAME =~ $rp/*"]
    if {[llength $cells]} {
        set fx [filter -quiet $cells {IS_LOC_FIXED || IS_BEL_FIXED}]
        if {[llength $fx]} { set_property IS_BEL_FIXED 0 $fx; set_property IS_LOC_FIXED 0 $fx }
        unplace_cell $cells
    }
    puts "PR: unplaced [llength $carry] RP CARRY8 with slice-mates ([llength $cells] cells)"
}

# Current LUT input-pin -> BEL-pin map as a LOCK_PINS value, or "" if ambiguous.
proc pr_lut_lock_str {c} {
    set m {}
    foreach p [get_pins -quiet -of_objects $c -filter {DIRECTION == IN}] {
        set bp [get_bel_pins -quiet -of_objects $p]
        if {[llength $bp] != 1} { return "" }
        lappend m "[get_property REF_PIN_NAME $p]:[lindex [split [get_property NAME $bp] /] end]"
    }
    return [join $m " "]
}

# Lock LUT pin maps: router pin swaps on static loads with fixed routes fail DFX DRC (18-1000).
proc pr_lock_lut_pins {cells label} {
    set t0 [clock seconds]
    set n 0; set pre 0; set skip 0; set fail 0; set i 0
    foreach c $cells {
        if {[incr i] % 50000 == 0} { puts "PR: $label LOCK_PINS $i/[llength $cells] ([expr {[clock seconds]-$t0}]s)"; flush stdout }
        if {[get_property LOCK_PINS $c] ne ""} { incr pre; continue }
        set ls [pr_lut_lock_str $c]
        if {$ls eq ""} { incr skip; continue }
        # Tolerated: the router keeps these inputs on the pins their fixed routes use.
        if {[catch {set_property LOCK_PINS $ls $c}]} { incr fail; continue }
        incr n
    }
    puts "PR: $label LOCK_PINS luts=[llength $cells] locked=$n already=$pre ambiguous=$skip failed=$fail ([expr {[clock seconds]-$t0}]s)"
}

proc pr_lock_static_lut_pins {rp} {
    set cells [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && REF_NAME =~ LUT* && STATUS != UNPLACED && NAME =~ WRAPPER/CL/* && NAME !~ $rp/*"]
    pr_lock_lut_pins $cells static
}

# Unplace whole macros that came in partially placed (leaf LOC lost on import).
proc pr_unplace_partial_macros {rp} {
    set unpl [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ WRAPPER/CL/* && NAME !~ $rp/* && STATUS == UNPLACED"]
    set parents [dict create]
    foreach c $unpl {
        set pc [get_cells -quiet [get_property PARENT $c]]
        if {[llength $pc] && [get_property -quiet PRIMITIVE_LEVEL $pc] eq "MACRO"} { dict set parents [get_property NAME $pc] $pc }
    }
    set n 0
    dict for {name pc} $parents {
        set kids [get_cells -quiet -filter {STATUS != UNPLACED} "$name/*"]
        if {[llength $kids]} {
            set_property IS_BEL_FIXED 0 $kids
            set_property IS_LOC_FIXED 0 $kids
            unplace_cell $pc
            incr n
        }
    }
    puts "PR: unplaced static primitives=[llength $unpl], partially placed macros reset=$n"
}

# Lock placement of all of WRAPPER/CL except the RP.
proc pr_lock_static_except_rp {rp} {
    set chain {}
    set p $rp
    while {$p ne "WRAPPER/CL"} { set p [file dirname $p]; lappend chain $p }
    set skip [dict create $rp 1]
    foreach a $chain { dict set skip $a 1 }
    set nh 0; set nl 0
    foreach a $chain {
        foreach c [get_cells -quiet "$a/*"] {
            if {[dict exists $skip [get_property NAME $c]]} { continue }
            if {[get_property IS_PRIMITIVE $c]} {
                if {[get_property STATUS $c] ne "UNPLACED"} {
                    set_property IS_BEL_FIXED 1 $c
                    set_property IS_LOC_FIXED 1 $c
                    incr nl
                }
            } else {
                lock_design -level placement $c
                incr nh
            }
        }
    }
    puts "PR: static placement locked: hierarchies=$nh leaves=$nl"
}

proc pr_tile_xy {cell} {
    set loc [get_property -quiet LOC $cell]
    if {$loc eq ""} { return "" }
    set t [get_tiles -quiet -of_objects [get_sites -quiet $loc]]
    if {[regexp {_X(\d+)Y(\d+)$} [get_property -quiet NAME $t] -> x y]} { return [list $x $y] }
    return ""
}
# Static-side leaf cells driven through RP boundary pin $p.
proc pr_static_ends {rp p} {
    set st {}
    foreach lp [get_pins -quiet -leaf -of_objects [get_nets -quiet -segments -of_objects $p]] {
        set c [get_cells -quiet -of_objects $lp]
        if {[llength $c] && ![string match "$rp/*" [get_property NAME $c]]} { lappend st $c }
    }
    return $st
}
# Put each io_request_bits_address PartPin near its static loads (rows 1..6 inside the RP edge);
# otherwise PartPins can't be assigned for loads far outside the region (18-4636).
proc pr_set_partpin_ranges {rp pblock} {
    set recs {}
    set ymin 1e9; set ymax -1
    foreach s [get_sites -quiet -of_objects [get_pblocks $pblock] -filter {SITE_TYPE =~ SLICE*}] {
        if {![regexp {_X(\d+)Y(\d+)$} [get_property NAME [get_tiles -quiet -of_objects $s]] -> tx ty]} { continue }
        if {![regexp {SLICE_X(\d+)Y(\d+)} [get_property NAME $s] -> sx sy]} { continue }
        lappend recs [list $tx $ty $sx $sy]
        if {$ty < $ymin} { set ymin $ty }
        if {$ty > $ymax} { set ymax $ty }
    }
    set n 0
    foreach p [get_pins -quiet -of_objects [get_cells $rp]] {
        if {![regexp {io_request_bits_address\[\d+\]$} [get_property NAME $p]]} { continue }
        set xs {}; set ys {}
        foreach c [pr_static_ends $rp $p] {
            set xy [pr_tile_xy $c]
            if {$xy ne ""} { lappend xs [lindex $xy 0]; lappend ys [lindex $xy 1] }
        }
        if {![llength $xs]} { continue }
        set lx [expr {int(([tcl::mathfunc::min {*}$xs] + [tcl::mathfunc::max {*}$xs]) / 2)}]
        if {[tcl::mathfunc::min {*}$ys] > $ymax} {
            set y0 [expr {$ymax-6}]; set y1 [expr {$ymax-1}]
        } elseif {[tcl::mathfunc::max {*}$ys] < $ymin} {
            set y0 [expr {$ymin+1}]; set y1 [expr {$ymin+6}]
        } else { continue }
        set sxs {}; set sys {}
        foreach r $recs {
            lassign $r tx ty sx sy
            if {$tx >= $lx-6 && $tx <= $lx+6 && $ty >= $y0 && $ty <= $y1} { lappend sxs $sx; lappend sys $sy }
        }
        if {![llength $sxs]} { continue }
        set rng "SLICE_X[tcl::mathfunc::min {*}$sxs]Y[tcl::mathfunc::min {*}$sys]:SLICE_X[tcl::mathfunc::max {*}$sxs]Y[tcl::mathfunc::max {*}$sys]"
        set_property HD.PARTPIN_RANGE $rng $p
        incr n
    }
    puts "PR: HD.PARTPIN_RANGE set on $n RP address pins (pblock INT rows $ymin..$ymax)"
}

# Unroute any static GND/VCC route that crosses the RP region (18-5228).
proc pr_const_nets_in_rp {pblock} {
    set pn [get_property NAME [get_pblocks $pblock]]
    if {[info exists ::PR_RP_SHAPE($pn)]} {
        set names {}; foreach k [dict keys $::PR_RP_SHAPE($pn)] { lassign [split $k ,] x y; lappend names INT_X${x}Y${y} }
        set nodes [get_nodes -quiet -of_objects [get_tiles -quiet $names]]
        return [filter -quiet [get_nets -quiet -of_objects $nodes] {TYPE == POWER || TYPE == GROUND}]
    }
    set xs {}; set ys {}
    foreach t [get_tiles -quiet -of_objects [get_sites -quiet -of_objects [get_pblocks $pblock]]] {
        if {[regexp {_X(\d+)Y(\d+)$} [get_property NAME $t] -> x y]} { lappend xs $x; lappend ys $y }
    }
    set xs [lsort -integer -unique $xs]; set ys [lsort -integer -unique $ys]
    set names {}
    for {set x [lindex $xs 0]} {$x <= [lindex $xs end]} {incr x} {
        for {set y [lindex $ys 0]} {$y <= [lindex $ys end]} {incr y} { lappend names INT_X${x}Y${y} }
    }
    set nodes [get_nodes -quiet -of_objects [get_tiles -quiet $names]]
    return [filter -quiet [get_nets -quiet -of_objects $nodes] {TYPE == POWER || TYPE == GROUND}]
}
proc pr_const_rp_repair {rp pblock label} {
    set bad [filter -quiet [pr_const_nets_in_rp $pblock] "NAME !~ $rp/*"]
    puts "PR: $label static constant nets using RP-region INT tiles: [llength $bad]"
    if {![llength $bad]} { return }
    set fixed [filter -quiet $bad {IS_ROUTE_FIXED}]
    if {[llength $fixed]} { set_property IS_ROUTE_FIXED 0 $fixed }
    route_design -unroute -nets $bad
    puts "PR: $label unrouted [llength $bad] static constant nets for re-route outside the RP"
}

# A static GND load just outside the RP may have tied off through the then-empty region in
# pass 1 and become unroutable (Route 35-534): free the static routes blocking its pin.
proc pr_rp_int_box {pblock} {
    set xs {}; set ys {}
    foreach t [get_tiles -quiet -of_objects [get_sites -quiet -of_objects [get_pblocks $pblock]]] {
        if {[regexp {_X(\d+)Y(\d+)$} [get_property NAME $t] -> x y]} { lappend xs $x; lappend ys $y }
    }
    return [list [tcl::mathfunc::min {*}$xs] [tcl::mathfunc::max {*}$xs] [tcl::mathfunc::min {*}$ys] [tcl::mathfunc::max {*}$ys]]
}
# Box for membership tests: the INT bounding box, or {S <footprint>} for a non-rectangular RP.
proc pr_rp_area {pblock} {
    set pn [get_property NAME [get_pblocks $pblock]]
    if {[info exists ::PR_RP_SHAPE($pn)]} { return [list S $::PR_RP_SHAPE($pn)] }
    return [pr_rp_int_box $pblock]
}
proc pr_in_box {name box} {
    if {[lindex $box 0] eq "S"} {
        if {![regexp {^INT_X(\d+)Y(\d+)$} $name -> x y]} { return 0 }
        return [dict exists [lindex $box 1] "$x,$y"]
    }
    lassign $box x0 x1 y0 y1
    if {![regexp {^INT_X(\d+)Y(\d+)$} $name -> x y]} { return 0 }
    return [expr {$x >= $x0 && $x <= $x1 && $y >= $y0 && $y <= $y1}]
}
proc pr_net_touches_box {n box} {
    foreach t [get_tiles -quiet -of_objects [get_nodes -quiet -of_objects $n] -filter {TYPE =~ INT*}] {
        if {[pr_in_box [get_property NAME $t] $box]} { return 1 }
    }
    return 0
}
proc pr_releasable {nets rp box {check_box 1}} {
    set sel {}; set seen [dict create]
    foreach n $nets {
        set nm [get_property NAME $n]
        if {[dict exists $seen $nm]} continue
        dict set seen $nm 1
        if {![string match WRAPPER/CL/* $nm] || [string match WRAPPER/CL/SH_DDR/* $nm] || [string match $rp/* $nm]} continue
        if {[get_property -quiet TYPE $n] in {GLOBAL_CLOCK POWER GROUND}} continue
        if {$check_box && [pr_net_touches_box $n $box]} continue
        lappend sel $n
    }
    return $sel
}
proc pr_release_rp_edge_gnd {rp pblock {band 2} {fx 2} {fy 4}} {
    set t0 [clock seconds]
    set box [pr_rp_area $pblock]
    set xs {}; set ys {}; set inpb [dict create]
    foreach s [get_sites -quiet -of_objects [get_pblocks $pblock] -filter {SITE_TYPE =~ SLICE*}] {
        if {[regexp {SLICE_X(\d+)Y(\d+)} [get_property NAME $s] -> x y]} { lappend xs $x; lappend ys $y; dict set inpb "$x,$y" 1 }
    }
    set x0 [tcl::mathfunc::min {*}$xs]; set x1 [tcl::mathfunc::max {*}$xs]
    set y0 [tcl::mathfunc::min {*}$ys]; set y1 [tcl::mathfunc::max {*}$ys]
    set names {}
    for {set y [expr {$y0-$band}]} {$y <= $y1+$band} {incr y} {
        for {set d 1} {$d <= $band} {incr d} { lappend names SLICE_X[expr {$x0-$d}]Y$y SLICE_X[expr {$x1+$d}]Y$y }
    }
    for {set x [expr {$x0-$band}]} {$x <= $x1+$band} {incr x} {
        for {set d 1} {$d <= $band} {incr d} { lappend names SLICE_X${x}Y[expr {$y0-$d}] SLICE_X${x}Y[expr {$y1+$d}] }
    }
    # Static notch/moat columns inside the RP's slice range (e.g. a static CARRY8 DI tied to GND, Route 35-7).
    if {[lindex $box 0] ne "S"} {
        for {set x $x0} {$x <= $x1} {incr x} {
            for {set y $y0} {$y <= $y1} {incr y} { if {![dict exists $inpb "$x,$y"]} { lappend names SLICE_X${x}Y$y } }
        }
    } else {
        # Non-rectangular: the bounding-box ring above misses concave edges, and the bounding box holds static area.
        # Use slices within $band of an RP slice, plus static slices whose INT tile is in the RP footprint.
        set names {}
        foreach k [dict keys $inpb] {
            lassign [split $k ,] x y
            for {set dx -$band} {$dx <= $band} {incr dx} { for {set dy -$band} {$dy <= $band} {incr dy} {
                if {![dict exists $inpb "[expr {$x+$dx}],[expr {$y+$dy}]"]} { lappend names SLICE_X[expr {$x+$dx}]Y[expr {$y+$dy}] }
            } }
        }
        set crs [get_clock_regions -quiet -of_objects [get_sites -quiet -of_objects [get_pblocks $pblock] -filter {SITE_TYPE =~ SLICE*}]]
        foreach s [get_sites -quiet -of_objects $crs -filter {SITE_TYPE =~ SLICE*}] {
            if {![regexp {SLICE_X(\d+)Y(\d+)} [get_property NAME $s] -> x y] || [dict exists $inpb "$x,$y"]} continue
            if {[regexp {_X(\d+)Y(\d+)$} [get_property NAME [get_tiles -of_objects $s]] -> tx ty] && [dict exists [lindex $box 1] "$tx,$ty"]} { lappend names [get_property NAME $s] }
        }
    }
    set sites [get_sites -quiet [lsort -unique $names]]
    set nload 0; set nblocked 0; set hold {}; set ints {}
    foreach c [get_cells -quiet -of_objects $sites -filter "IS_PRIMITIVE && NAME =~ WRAPPER/CL/* && NAME !~ $rp/*"] {
        foreach p [get_pins -quiet -of_objects $c -filter {DIRECTION == IN}] {
            if {[get_property -quiet TYPE [get_nets -quiet -of_objects $p]] ne "GROUND"} continue
            foreach sp [get_site_pins -quiet -of_objects $p] {
                incr nload
                set node [get_nodes -quiet -of_objects $sp]
                set d1 [get_nodes -quiet -uphill -of_objects $node]
                set open 0; set occ {}
                foreach u $d1 {
                    if {[string match */VCC_WIRE [get_property NAME $u]]} continue
                    set un [get_nets -quiet -of_objects $u]
                    if {[llength $un]} { lappend occ [get_property NAME $u]; continue }
                    foreach u2 [get_nodes -quiet -uphill -of_objects $u] {
                        if {[llength [get_nets -quiet -of_objects $u2]]} continue
                        set out 1
                        foreach t [get_tiles -quiet -of_objects $u2 -filter {TYPE =~ INT*}] { if {[pr_in_box [get_property NAME $t] $box]} { set out 0 } }
                        if {$out} { set open 1; break }
                    }
                    if {$open} break
                }
                if {$open} continue
                incr nblocked
                lappend hold {*}$occ
                foreach t [get_tiles -quiet -of_objects $node -filter {TYPE =~ INT*}] { lappend ints [get_property NAME $t] }
                puts "PR: rp-edge GND load blocked: [get_property NAME $p] at [get_property NAME $sp] (first-hop nodes held [llength $occ])"
            }
        }
    }
    set unets {}
    if {[llength $hold]} { set unets [pr_releasable [get_nets -quiet -of_objects [get_nodes -quiet [lsort -unique $hold]]] $rp $box 0] }
    set fnames {}
    foreach it [lsort -unique $ints] {
        if {![regexp {INT_X(\d+)Y(\d+)} $it -> tx ty]} continue
        for {set i -$fx} {$i <= $fx} {incr i} { for {set j -$fy} {$j <= $fy} {incr j} {
            set nm INT_X[expr {$tx+$i}]Y[expr {$ty+$j}]
            if {![pr_in_box $nm $box]} { lappend fnames $nm }
        } }
    }
    set fnets {}
    if {[llength $fnames]} { set fnets [pr_releasable [get_nets -quiet -of_objects [get_nodes -quiet -of_objects [get_tiles -quiet [lsort -unique $fnames]]]] $rp $box] }
    set f 0
    foreach grp [list $fnets $unets] {
        if {![llength $grp]} continue
        set fx_ [filter -quiet $grp {IS_ROUTE_FIXED}]
        if {[llength $fx_]} { set_property IS_ROUTE_FIXED 0 $fx_; incr f [llength $fx_] }
    }
    if {[llength $unets]} { route_design -unroute -nets $unets }
    puts "PR: rp-edge GND release: RP slices X$x0..$x1 Y$y0..$y1 INT box [expr {[lindex $box 0] eq "S" ? "non-rectangular ([dict size [lindex $box 1]] tiles)" : $box}] band=$band edge sites=[llength $sites] static GND loads=$nload blocked=$nblocked unrouted=[llength $unets] unfixed=$f ([expr {[clock seconds]-$t0}]s)"
    return [llength $unets]
}

# Route only the RP and its boundary (after place_design; no phys_opt, it changes static cells).
proc pr_route_rp {rp pblock} {
    set bnets [get_nets -quiet -of_objects [get_pins -quiet $rp/*]]
    set bsig [filter -quiet $bnets {TYPE != GLOBAL_CLOCK}]
    set bclk [filter -quiet $bnets {TYPE == GLOBAL_CLOCK}]
    puts "PR: boundary nets=[llength $bnets] signal=[llength $bsig] clock=[llength $bclk]"
    set fixed [filter -quiet $bnets {IS_ROUTE_FIXED}]
    if {[llength $fixed]} { set_property IS_ROUTE_FIXED 0 $fixed }
    # Parent routes of boundary nets do not reach the new PartPins.
    if {[llength $bsig]} { route_design -unroute -nets $bsig }
    # The RP clock must be rebuilt for the new loads (Route 35-359 is expected here).
    if {[llength $bclk]} {
        route_design -unroute -nets $bclk
        update_clock_routing
    }
    # Static loads of the boundary keep their LUT pin maps (normally all locked already).
    set xun [get_nets -quiet -hierarchical -top_net_of_hierarchical_group \
                 -filter "(ROUTE_STATUS == UNROUTED || ROUTE_STATUS == PARTIAL) && TYPE == SIGNAL && NAME !~ $rp/*"]
    set loads [get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects [concat $bnets $xun]] \
                   -filter "REF_NAME =~ LUT* && STATUS != UNPLACED && NAME !~ $rp/*"]
    pr_lock_lut_pins $loads boundary
    # Fix every routed static net so route_design touches only RP/boundary nets.
    set st [get_nets -quiet -hierarchical -top_net_of_hierarchical_group \
                -filter "ROUTE_STATUS == ROUTED && IS_ROUTE_FIXED == 0 && NAME !~ $rp/*"]
    if {[llength $st]} { set_property IS_ROUTE_FIXED 1 $st }
    puts "PR: fixed [llength $st] routed static nets; unrouted static signal nets=[llength $xun]"
    pr_release_rp_edge_gnd $rp $pblock
    if {[llength [info procs pr_release_load_holders]]} { pr_release_load_holders $rp }
    pr_const_rp_repair $rp $pblock pre_route
    if {[catch {route_design} e]} {
        puts "PR: route_design failed, retrying once after releasing unfixed conflicts: [string range $e 0 400]"
        set cn [get_nets -quiet -hierarchical -top_net_of_hierarchical_group -filter {ROUTE_STATUS == CONFLICTS && IS_ROUTE_FIXED == 0}]
        if {[llength $cn]} { route_design -unroute -nets $cn }
        if {[llength [info procs pr_unfix_edge_static]]} { pr_unfix_edge_static $rp $pblock }
        pr_const_rp_repair $rp $pblock retry
        route_design
    }
}

# Every non-internal primitive is placed.
proc pr_check_placed {label} {
    set unpl [get_cells -quiet -hierarchical -filter {IS_PRIMITIVE && STATUS != PLACED && STATUS != FIXED && PRIMITIVE_LEVEL != INTERNAL && REF_NAME != VCC && REF_NAME != GND}]
    if {[llength $unpl]} { error "PR: ${label}: [llength $unpl] unplaced primitives, e.g. [lrange $unpl 0 3]" }
    puts "PR: ${label}: all primitives placed"
}
