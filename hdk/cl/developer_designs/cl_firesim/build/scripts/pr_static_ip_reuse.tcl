# Pass 1: find static hierarchies next to the RP that must keep their interfaces.
proc pr_reuse_one {path} {
    set literal [string map [list \\ \\\\ \" \\\"] $path]
    set cells [get_cells -hierarchical -quiet -filter [format {NAME == "%s"} $literal]]
    if {[llength $cells] != 1} {error "PR reuse: expected exactly one cell: $path"}
    return [lindex $cells 0]
}
# The preserved hierarchies must not overlap the RP.
proc pr_reuse_guard_static {paths child} {
    foreach path $paths {
        pr_reuse_one $path
        if {$path eq $child || [string first ${child}/ $path] == 0 || [string first ${path}/ $child] == 0} {
            error "PR reuse: static IP overlaps child hierarchy: $path / $child"
        }
    }
}

# Static siblings along the RPs' ancestor chains that contain LUTRAM (their placement must be kept).
# One filtered RAM query (reading REF_NAME per primitive took minutes per RP).
proc pr_reuse_memory_branches {container children} {
    set ancestors [dict create]
    foreach child $children {
        if {[string first ${container}/ $child] != 0} {error "PR reuse: child outside container"}
        set path $child
        while {$path ne $container} { set path [file dirname $path]; dict set ancestors $path 1 }
    }
    set roots [dict create]
    foreach name [get_property NAME [get_cells -hierarchical -filter {IS_PRIMITIVE == 0}]] {
        if {[dict exists $ancestors [file dirname $name]] && ![dict exists $ancestors $name] && $name ni $children} {
            dict set roots $name 0
        }
    }
    foreach name [get_property NAME [get_cells -hierarchical -filter {IS_PRIMITIVE && REF_NAME =~ RAM* && REF_NAME !~ RAMB*}]] {
        set p [file dirname $name]
        while {$p ne "." && $p ne $container} {
            if {[dict exists $roots $p]} { dict incr roots $p; break }
            set p [file dirname $p]
        }
    }
    set selected {}
    foreach root [lsort [dict keys $roots]] {
        if {[dict get $roots $root] > 0} {lappend selected $root}
    }
    # SH_DDR last.
    set ddr ${container}/SH_DDR
    set index [lsearch -exact $selected $ddr]
    if {$index >= 0} {set selected [lreplace $selected $index $index]; lappend selected $ddr}
    if {![llength $selected]} {error "PR reuse: no distributed-memory static branches"}
    foreach child $children { pr_reuse_guard_static $selected $child }
    return $selected
}
