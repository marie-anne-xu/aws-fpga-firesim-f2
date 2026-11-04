# After pr_recombine the CL clock re-routed for the nested RPs can keep antenna stubs (nets with routing errors in
# report_route_status -ignore_cache). Re-routing just those nets clears them; timing is unchanged.
proc pr_repair_clock_antennas {} {
    set st [report_route_status -ignore_cache -return_string]
    set e 0; regexp {# of nets with routing errors\.*\s*:\s*(\d+)} $st -> e
    if {$e == 0} { return 0 }
    set a [get_nets -quiet -hierarchical -filter {ROUTE_STATUS == ANTENNAS}]
    if {![llength $a]} {
        # fall back to the parent net names listed under "Nets with Antennas or Islands"
        set tmp [file normalize ./pr_rrs_antennas.txt]
        report_route_status -ignore_cache -list_all_nets -file $tmp
        set fh [open $tmp]; set in 0; set names {}
        while {[gets $fh l] >= 0} {
            if {[string match "Nets with Antennas*" $l]} { set in 1; continue }
            if {$in && [regexp {^\S} $l]} { break }
            if {$in && [regexp {^\s{4}(\S+)\s*$} $l -> nm]} { lappend names $nm }
        }
        close $fh
        foreach nm $names { set n [get_nets -quiet $nm]; if {[llength $n]} { lappend a $n } }
    }
    puts "PR: $e net(s) with routing errors after recombine; antenna nets: [llength $a] [lrange $a 0 3]"
    if {![llength $a]} { return 0 }
    set fx [filter -quiet $a {IS_ROUTE_FIXED}]
    if {[llength $fx]} { set_property IS_ROUTE_FIXED 0 $fx }
    set t [clock seconds]
    route_design -nets $a
    puts "PR: re-routed [llength $a] antenna net(s) in [expr {[clock seconds] - $t}]s"
    return [llength $a]
}
