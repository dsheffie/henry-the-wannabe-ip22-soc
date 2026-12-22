# cl_henry clock crossings.
# The henry clock comes from an MMCM on clk_main_a0, so Vivado treats the two as
# related and would time every crossing as a synchronous path.  Every crossing
# is a synchronizer or bundled data held stable across a synchronized handshake
# (f2_axil_cdc) or an XPM async FIFO (which carries its own constraints), so
# bound each direction by one period of the destination clock instead.
# set_clock_groups is deliberately NOT used: it would override the XPM FIFOs'
# own set_max_delay constraints.
set henry_clk [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *u_henry_mmcm/CLKOUT0}]]
set main_clk  [get_clocks -of_objects [get_ports clk_main_a0]]
set_max_delay -datapath_only -from $main_clk -to $henry_clk [get_property PERIOD $henry_clk]
set_max_delay -datapath_only -from $henry_clk -to $main_clk [get_property PERIOD $main_clk]
