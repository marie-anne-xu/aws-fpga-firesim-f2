# Base pass 1 (sourced by build_level_1_cl.tcl before opt_design): reserve one region per future nested RP
# so pass 2 (main_pr_subdivide.tcl) can reuse pass 1's static placement and routing.
if {$pr_nested_parent} {
    source ${CL_DIR}/build/scripts/pr_utils.tcl
    lassign [pr_read_paths ${checkpoints_dir}/${CL}.pr_partition_paths.txt] seed_mods seed_paths
    if {![llength $seed_paths]} {error "PR seed: no nested child"}
    set seed_full {}
    foreach seed_path $seed_paths {
        if {![string match "WRAPPER/*" $seed_path]} {set seed_path WRAPPER/CL/$seed_path}
        if {[llength [get_cells -quiet $seed_path]] != 1} {error "PR seed: populated child missing: $seed_path"}
        lappend seed_full $seed_path
    }
    set seed_paths $seed_full
    # Recipe pr_region: one region per RP, ';'-separated.
    set seed_regions [split [pr_env FIRESIM_PR_NESTED_REGION] ";"]
    if {![llength $seed_regions]} {
        # No recipe pr_region: derive the regions in a separate Vivado on a copy (opt + Quick place), so this design is untouched.
        set t0 [clock milliseconds]
        set pre_dcp ${checkpoints_dir}/${CL}.${TAG}.pre_region.dcp
        set region_file ${checkpoints_dir}/${CL}.${TAG}.derived_region.txt
        write_checkpoint -force $pre_dcp
        file delete -force $region_file
        if {[catch {exec vivado -mode batch -nojournal -log ${checkpoints_dir}/${CL}.${TAG}.derive_region.log \
                -source ${CL_DIR}/build/scripts/pr_derive_region.tcl -tclargs $pre_dcp [join $seed_paths ,] $region_file >@ stdout 2>@ stderr} err] \
                || ![file exists $region_file]} {
            error "PR seed: region derivation failed for [llength $seed_paths] RP(s) (see ${CL}.${TAG}.derive_region.log)"
        }
        set fh [open $region_file r]; set seed_regions [split [string trim [read $fh]] "\n"]; close $fh
        puts "PR_TIME derive_region [expr {([clock milliseconds] - $t0) / 1000.0}]"
    }
    if {[llength $seed_regions] != [llength $seed_paths]} {
        error "PR seed: [llength $seed_regions] regions for [llength $seed_paths] RPs"
    }
    set i 0
    foreach seed_path $seed_paths seed_region $seed_regions {
        set seed_region [string trim $seed_region]
        puts "PR: RP $i region $seed_region <- $seed_path"
        set pb pblock_rp_seed_$i
        if {[llength [get_pblocks -quiet $pb]]} {error "PR seed: pblock name already used: $pb"}
        create_pblock $pb
        # A region is one or more ranges (non-rectangular regions are several CLOCKREGION rectangles).
        foreach rng $seed_region { resize_pblock $pb -add $rng }
        set_property SNAPPING_MODE ON [get_pblocks $pb]
        set_property EXCLUDE_PLACEMENT true [get_pblocks $pb]
        add_cells_to_pblock $pb [get_cells $seed_path]
        pr_check_seed_region $pb
        puts "PR seed: $pb requested=$seed_region GRID_RANGES=[get_property GRID_RANGES [get_pblocks $pb]] DERIVED_RANGES=[get_property DERIVED_RANGES [get_pblocks $pb]]"
        incr i
    }
    # Keep static hierarchy interfaces intact so pass 2 can import the cells unchanged.
    source ${CL_DIR}/build/scripts/pr_static_ip_reuse.tcl
    set pr_seed_static_paths [pr_reuse_memory_branches WRAPPER/CL $seed_paths]
    foreach path $pr_seed_static_paths {set_property DONT_TOUCH true [pr_reuse_one $path]}
    puts "PR seed: preserving [llength $pr_seed_static_paths] static hierarchy interfaces before implementation"
    # The nested base inherits this static timing; Explore closes it (build_level_1_cl.tcl reads these).
    set PLACE_DIRECT   Explore
    set PHY_OPT_DIRECT Explore
    set ROUTE_DIRECT   Explore
    puts "PR seed: nested parent directives place=$PLACE_DIRECT phys_opt=$PHY_OPT_DIRECT route=$ROUTE_DIRECT"
}
