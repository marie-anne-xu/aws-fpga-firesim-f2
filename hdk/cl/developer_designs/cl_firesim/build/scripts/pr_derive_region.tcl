# Pick the RP clock-region rectangle from where the RM places in an unconstrained placed design:
# smallest legal rectangle (one SLR, inside pblock_CL, no shell/DDR, capacity >= margin x needs).

proc pr_cr_xy {cr} {
    if {[regexp {^X(\d+)Y(\d+)$} $cr -> x y]} { return [list $x $y] }
    return {}
}

proc pr_region_capacity {crs allowed} {
    # slices, slicem, bram36, dsp, shell/DDR occupants, sites outside pblock_CL, slrs
    set sl 0; set sm 0; set br 0; set ds 0; set bad 0; set out 0; set slrs [dict create]
    foreach cr $crs {
        set crobj [get_clock_regions -quiet $cr]
        if {$crobj eq ""} { return {} }
        foreach s [get_sites -quiet -of_objects $crobj -filter {SITE_TYPE =~ SLICE*}] {
            incr sl
            if {[get_property SITE_TYPE $s] eq "SLICEM"} { incr sm }
            if {![dict exists $allowed [get_property NAME $s]]} { incr out }
            dict set slrs [get_property NAME [get_slrs -of_objects $s]] 1
            foreach o [get_cells -quiet -of_objects $s] {
                set n [get_property NAME $o]
                if {![string match WRAPPER/CL/* $n] || [string match WRAPPER/CL/SH_DDR/* $n]} { incr bad }
            }
        }
        # By name: an empty RAMB36 site's SITE_TYPE is RAMBFIFO36, so SITE_TYPE == RAMB36 counted only used sites.
        incr br [llength [get_sites -quiet -of_objects $crobj -filter {NAME =~ RAMB36_*}]]
        incr ds [llength [get_sites -quiet -of_objects $crobj -filter {SITE_TYPE == DSP48E2}]]
    }
    return [list $sl $sm $br $ds $bad $out [dict size $slrs]]
}

# Resource needs of an RP's current netlist, in pr_derive_region's needs format.
proc pr_rm_needs {rp} {
    set cells [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ $rp/*"]
    set n [dict create lut 0 ff 0 lutram 0 bram 0 dsp 0]
    foreach ref [get_property REF_NAME $cells] {
        if {[string match LUT* $ref]} { dict incr n lut
        } elseif {[string match FD* $ref]} { dict incr n ff
        } elseif {[string match RAMB36* $ref]} { dict incr n bram
        } elseif {[string match RAMB18* $ref]} { dict set n bram [expr {[dict get $n bram] + 0.5}]
        } elseif {[string match RAM* $ref]} { dict incr n lutram
        } elseif {[string match DSP* $ref]} { dict incr n dsp }
    }
    return $n
}

proc pr_derive_region {rp needs {margin 3.0} {min_slices 3000} {max_crs 4}} {
    set need [dict merge {lut 0 ff 0 lutram 0 bram 0 dsp 0} $needs]
    # 1. where the RM sits now
    set rm [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ $rp/* && STATUS != UNPLACED"]
    if {![llength $rm]} { error "PR region: no placed primitives under $rp (need a placed reference design)" }
    set hist [dict create]
    foreach c $rm {
        set s [get_sites -quiet [get_property LOC $c]]
        if {$s eq ""} continue
        dict incr hist [get_property NAME [get_clock_regions -of_objects $s]]
    }
    set dom [lindex [lsort -stride 2 -index 1 -integer -decreasing $hist] 0]
    puts "PR region: RM [llength $rm] placed cells by clock region: $hist (dominant $dom)"
    # 2. centroid of static neighbours over low-fanout data nets
    set cx 0.0; set cy 0.0; set w 0
    foreach p [get_pins -quiet -of_objects [get_cells $rp]] {
        set n [get_nets -quiet -of_objects $p]
        if {$n eq "" || [get_property TYPE $n] ne "SIGNAL" || [get_property FLAT_PIN_COUNT $n] > 64} continue
        foreach c [get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects $n] -filter "IS_PRIMITIVE && NAME !~ $rp/*"] {
            set s [get_sites -quiet [get_property LOC $c]]
            if {$s eq ""} continue
            set xy [pr_cr_xy [get_property NAME [get_clock_regions -of_objects $s]]]
            if {![llength $xy]} continue
            set cx [expr {$cx + [lindex $xy 0]}]; set cy [expr {$cy + [lindex $xy 1]}]; incr w
        }
    }
    if {$w} { set cx [expr {$cx / $w}]; set cy [expr {$cy / $w}] } else { lassign [pr_cr_xy $dom] cx cy }
    puts "PR region: static-neighbour centroid (clock-region grid) X=[format %.2f $cx] Y=[format %.2f $cy] from $w endpoints"
    # 3. candidate rectangles containing the dominant clock region
    set allowed [dict create]
    foreach s [get_sites -of_objects [get_pblocks pblock_CL]] { dict set allowed [get_property NAME $s] 1 }
    lassign [pr_cr_xy $dom] dx dy
    set best {}
    # Fewest clock regions rank first, so stop at the first size with a legal rectangle.
    for {set ncr 1} {$ncr <= $max_crs && ![llength $best]} {incr ncr} {
    foreach wdt {1 2 3 4} {
        foreach hgt {1 2 3 4} {
            if {$wdt * $hgt != $ncr} continue
            for {set x0 [expr {$dx - $wdt + 1}]} {$x0 <= $dx} {incr x0} {
                for {set y0 [expr {$dy - $hgt + 1}]} {$y0 <= $dy} {incr y0} {
                    if {$x0 < 0 || $y0 < 0} continue
                    set x1 [expr {$x0 + $wdt - 1}]; set y1 [expr {$y0 + $hgt - 1}]
                    set crs {}
                    for {set x $x0} {$x <= $x1} {incr x} { for {set y $y0} {$y <= $y1} {incr y} { lappend crs X${x}Y${y} } }
                    set cap [pr_region_capacity $crs $allowed]
                    if {![llength $cap]} continue
                    lassign $cap sl sm br ds bad out nslr
                    set why {}
                    if {$nslr != 1} { lappend why "spans $nslr SLRs" }
                    if {$out} { lappend why "$out sites outside pblock_CL" }
                    if {$bad} { lappend why "$bad shell/DDR cells" }
                    if {$sl < $min_slices} { lappend why "$sl < $min_slices slices" }
                    if {$sl * 8 < $margin * [dict get $need lut]} { lappend why "LUT capacity" }
                    if {$sl * 16 < $margin * [dict get $need ff]} { lappend why "FF capacity" }
                    if {$sm * 8 < $margin * [dict get $need lutram]} { lappend why "LUTRAM capacity" }
                    if {$br < $margin * [dict get $need bram]} { lappend why "BRAM capacity" }
                    if {$ds < $margin * [dict get $need dsp]} { lappend why "DSP capacity" }
                    set inside 0
                    foreach cr $crs { if {[dict exists $hist $cr]} { incr inside [dict get $hist $cr] } }
                    set dist [expr {abs(($x0 + $x1) / 2.0 - $cx) + abs(($y0 + $y1) / 2.0 - $cy)}]
                    set region CLOCKREGION_X${x0}Y${y0}:CLOCKREGION_X${x1}Y${y1}
                    puts [format "PR region: candidate %-40s crs=%d slices=%d slicem=%d bram=%d dsp=%d rm_inside=%d dist=%.2f %s" \
                          $region [llength $crs] $sl $sm $br $ds $inside $dist [expr {[llength $why] ? "REJECT: [join $why {, }]" : "ok"}]]
                    if {![llength $why]} { lappend best [list [llength $crs] [expr {-$inside}] $dist $region] }
                }
            }
        }
    }
    }
    if {![llength $best]} { error "PR region: no legal candidate around $dom (raise max_crs or check needs)" }
    # rank: fewest clock regions, then most RM cells already inside, then nearest the neighbour centroid
    set best_sorted [lsort -command {apply {{a b} {
        foreach i {0 1} { if {[lindex $a $i] != [lindex $b $i]} { return [expr {[lindex $a $i] < [lindex $b $i] ? -1 : 1}] } }
        return [expr {[lindex $a 2] < [lindex $b 2] ? -1 : ([lindex $a 2] > [lindex $b 2])}] }}} $best]
    set pick [lindex $best_sorted 0 3]
    puts "PR_REGION $pick"
    return $pick
}

# Several RPs: per-clock-region stats cached once (pr_region_capacity per candidate took ~7 min per RP), and the RP
# need not contain its dominant clock region (it may hold shell cells).
# CR name -> {slices slicem bram36 dsp shell/DDR-occupants outside-pblock_CL slr}
proc pr_cr_stats {} {
    set allowed [dict create]
    foreach s [get_sites -of_objects [get_pblocks pblock_CL] -filter {SITE_TYPE =~ SLICE*}] { dict set allowed $s 1 }
    set st [dict create]
    foreach cr [get_clock_regions] {
        set sl [get_sites -quiet -of_objects $cr -filter {SITE_TYPE =~ SLICE*}]
        if {![llength $sl]} continue
        set sm [llength [filter $sl {SITE_TYPE == SLICEM}]]
        set out 0; foreach s $sl { if {![dict exists $allowed $s]} { incr out } }
        set bad 0
        set occ [get_cells -quiet -of_objects $sl]
        foreach n [expr {[llength $occ] ? [get_property NAME $occ] : {}}] {
            if {![string match WRAPPER/CL/* $n] || [string match WRAPPER/CL/SH_DDR/* $n]} { incr bad }
        }
        set br [llength [get_sites -quiet -of_objects $cr -filter {NAME =~ RAMB36_*}]]
        set ds [llength [get_sites -quiet -of_objects $cr -filter {SITE_TYPE == DSP48E2}]]
        set slr [get_property NAME [get_slrs -of_objects [lindex $sl 0]]]
        dict set st [get_property NAME $cr] [list [llength $sl] $sm $br $ds $bad $out $slr]
    }
    return $st
}

# Clock-region set -> CLOCKREGION ranges (column runs, equal runs in adjacent columns merged), space-separated.
proc pr_crs_to_ranges {crs} {
    set cols [dict create]
    foreach cr $crs { lassign [pr_cr_xy $cr] x y; dict lappend cols $x $y }
    set runs {}
    foreach x [lsort -integer [dict keys $cols]] {
        set ys [lsort -integer -unique [dict get $cols $x]]
        set y0 [lindex $ys 0]; set yp $y0
        foreach y [lrange $ys 1 end] { if {$y != $yp + 1} { lappend runs [list $x $y0 $yp]; set y0 $y }; set yp $y }
        lappend runs [list $x $y0 $yp]
    }
    # merge runs with the same rows in consecutive columns
    set rects {}
    foreach r $runs {
        lassign $r x y0 y1
        set merged 0
        for {set i 0} {$i < [llength $rects]} {incr i} {
            lassign [lindex $rects $i] rx0 rx1 ry0 ry1
            if {$ry0 == $y0 && $ry1 == $y1 && $rx1 == $x - 1} { lset rects $i [list $rx0 $x $ry0 $ry1]; set merged 1; break }
        }
        if {!$merged} { lappend rects [list $x $x $y0 $y1] }
    }
    set out {}
    foreach r $rects { lassign $r x0 x1 y0 y1; lappend out CLOCKREGION_X${x0}Y${y0}:CLOCKREGION_X${x1}Y${y1} }
    return [join $out " "]
}

# Legal region for one of several RPs: no clock region in $taken, same SLR as the RP's dominant clock region.
# Candidates: rectangles up to 4x4 clock regions, and (UG909: an RP pblock may be several contiguous rectangles)
# unions of two such rectangles that share an edge or overlap. Rank fewest clock regions, then distance from the RP's
# placed-cell centroid (+0.5 clock region for a non-rectangular shape: simpler shapes route more easily), then most
# RP cells inside.
# Returns {region crs}; region is one or more space-separated CLOCKREGION ranges.
proc pr_derive_disjoint {rp st taken {margin 3.0} {min_slices 3000} {max_crs 12}} {
    set need [pr_rm_needs $rp]
    set hist [dict create]
    foreach c [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ $rp/* && STATUS != UNPLACED"] {
        set s [get_sites -quiet [get_property LOC $c]]
        if {$s ne ""} { dict incr hist [get_property NAME [get_clock_regions -of_objects $s]] }
    }
    if {![dict size $hist]} { error "PR region: no placed primitives under $rp" }
    set cx 0.0; set cy 0.0; set w 0
    dict for {cr n} $hist { lassign [pr_cr_xy $cr] x y; set cx [expr {$cx + $x*$n}]; set cy [expr {$cy + $y*$n}]; incr w $n }
    set cx [expr {$cx/$w}]; set cy [expr {$cy/$w}]
    set dom [lindex [lsort -stride 2 -index 1 -integer -decreasing $hist] 0]
    set domslr [lindex [dict get $st $dom] 6]
    # Usable clock regions: in the dominant SLR, not taken, inside pblock_CL, no shell/DDR cells.
    set use [dict create]
    set xmax 0; set ymax 0
    dict for {cr v} $st {
        lassign [pr_cr_xy $cr] x y
        if {$x > $xmax} { set xmax $x }; if {$y > $ymax} { set ymax $y }
        lassign $v a b c d e f g
        if {$g eq $domslr && !$e && !$f && $cr ni $taken} { dict set use $cr 1 }
    }
    # Rectangles of usable clock regions (x0 x1 y0 y1).
    set rects {}
    for {set x0 0} {$x0 <= $xmax} {incr x0} { for {set y0 0} {$y0 <= $ymax} {incr y0} {
      foreach wd {1 2 3 4} { foreach ht {1 2 3 4} {
        if {$wd*$ht > $max_crs} continue
        set ok 1
        for {set x $x0} {$x < $x0+$wd && $ok} {incr x} { for {set y $y0} {$y < $y0+$ht} {incr y} {
            if {![dict exists $use X${x}Y${y}]} { set ok 0; break } } }
        if {$ok} { lappend rects [list $x0 [expr {$x0+$wd-1}] $y0 [expr {$y0+$ht-1}]] }
      } }
    } }
    # Candidate clock-region sets: each rectangle, and connected unions of two rectangles that are not rectangles.
    set cands [dict create]
    foreach r $rects {
        lassign $r x0 x1 y0 y1
        set crs {}; for {set x $x0} {$x <= $x1} {incr x} { for {set y $y0} {$y <= $y1} {incr y} { lappend crs X${x}Y${y} } }
        dict set cands [lsort $crs] 0
    }
    set nr [llength $rects]
    for {set i 0} {$i < $nr} {incr i} {
        lassign [lindex $rects $i] ax0 ax1 ay0 ay1
        for {set j [expr {$i+1}]} {$j < $nr} {incr j} {
            lassign [lindex $rects $j] bx0 bx1 by0 by1
            set xo [expr {$ax0 <= $bx1 && $bx0 <= $ax1}]; set yo [expr {$ay0 <= $by1 && $by0 <= $ay1}]
            set xa [expr {$ax0 <= $bx1+1 && $bx0 <= $ax1+1}]; set ya [expr {$ay0 <= $by1+1 && $by0 <= $ay1+1}]
            if {!(($xo && $ya) || ($yo && $xa))} continue
            set u [dict create]
            foreach {rx0 rx1 ry0 ry1} [list $ax0 $ax1 $ay0 $ay1 $bx0 $bx1 $by0 $by1] {
                for {set x $rx0} {$x <= $rx1} {incr x} { for {set y $ry0} {$y <= $ry1} {incr y} { dict set u X${x}Y${y} 1 } }
            }
            if {[dict size $u] > $max_crs} continue
            set key [lsort [dict keys $u]]
            if {[dict exists $cands $key]} continue
            # skip unions that are themselves rectangles (already candidates)
            set ux0 [expr {min($ax0,$bx0)}]; set ux1 [expr {max($ax1,$bx1)}]; set uy0 [expr {min($ay0,$by0)}]; set uy1 [expr {max($ay1,$by1)}]
            if {[dict size $u] == ($ux1-$ux0+1)*($uy1-$uy0+1)} continue
            dict set cands $key 1
        }
    }
    set best {}
    dict for {crs nonrect} $cands {
        set sl 0; set sm 0; set br 0; set ds 0; set inside 0; set mx 0.0; set my 0.0
        foreach cr $crs { lassign [dict get $st $cr] a b c d; incr sl $a; incr sm $b; incr br $c; incr ds $d
            if {[dict exists $hist $cr]} { incr inside [dict get $hist $cr] }
            lassign [pr_cr_xy $cr] x y; set mx [expr {$mx + $x}]; set my [expr {$my + $y}] }
        if {$sl < $min_slices} continue
        if {$sl*8 < $margin*[dict get $need lut] || $sl*16 < $margin*[dict get $need ff] || $sm*8 < $margin*[dict get $need lutram]
            || $br < $margin*[dict get $need bram] || $ds < $margin*[dict get $need dsp]} continue
        set n [llength $crs]
        set dist [expr {abs($mx/$n - $cx) + abs($my/$n - $cy)}]
        lappend best [list $n [expr {$dist + 0.5*$nonrect}] [expr {-$inside}] $crs $nonrect $dist]
    }
    if {![llength $best]} { error "PR region: no legal region for $rp disjoint from {$taken}" }
    set b [lindex [lsort -command {apply {{a b} { foreach i {0 1 2} { if {[lindex $a $i] != [lindex $b $i]} { return [expr {[lindex $a $i] < [lindex $b $i] ? -1 : 1}] } }; return 0 }}} $best] 0]
    set region [pr_crs_to_ranges [lindex $b 3]]
    puts "PR region: $rp needs=$need hist=$hist centroid=[format %.2f,%.2f $cx $cy] candidates=[llength $best] -> $region (crs=[lindex $b 0] shape=[expr {[lindex $b 4] ? "non-rectangular" : "rectangle"}] dist=[format %.2f [lindex $b 5]] inside=[expr {-[lindex $b 2]}])"
    return [list $region [lindex $b 3]]
}

# Standalone (pr_seed_reservation.tcl): vivado -source pr_derive_region.tcl -tclargs <unplaced.dcp> <rp[,rp...]> <out_file>
# Writes one region per line, in RP order.
if {[info exists argv] && [llength $argv] == 3 && ![llength [get_designs -quiet]]} {
    lassign $argv dcp rp_list out_file
    set rps [split $rp_list ,]
    open_checkpoint $dcp
    opt_design
    place_design -directive Quick
    set regions {}
    if {[llength $rps] == 1} {
        # Up to 12 clock regions: an automatically chosen RP can be large (e.g. bpd needs 6).
        set rp [lindex $rps 0]
        set rect [pr_derive_region $rp [pr_rm_needs $rp] 3.0 3000 12]
        # A non-rectangular region replaces the rectangle only if it needs fewer clock regions.
        lassign [split [string map {CLOCKREGION_ ""} $rect] :] a b
        lassign [pr_cr_xy $a] x0 y0; lassign [pr_cr_xy $b] x1 y1
        set nrect [expr {(abs($x1-$x0)+1) * (abs($y1-$y0)+1)}]
        if {![catch {pr_derive_disjoint $rp [pr_cr_stats] {}} r] && [llength [lindex $r 0]] > 1 && [llength [lindex $r 1]] < $nrect} {
            puts "PR region: non-rectangular [lindex $r 0] ([llength [lindex $r 1]] clock regions) replaces $rect ($nrect)"
            set rect [lindex $r 0]
        }
        lappend regions $rect
    } else {
        set st [pr_cr_stats]
        set taken {}
        foreach rp $rps {
            lassign [pr_derive_disjoint $rp $st $taken] region crs
            lappend regions $region
            lappend taken {*}$crs
        }
    }
    set fh [open $out_file w]; puts $fh [join $regions \n]; close $fh
}
