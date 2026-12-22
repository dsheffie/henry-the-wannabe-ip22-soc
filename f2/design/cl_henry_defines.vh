`ifndef CL_HENRY_DEFINES
`define CL_HENRY_DEFINES
  `ifndef CL_NAME
    `define CL_NAME cl_henry
  `endif
  /* PCIe IDs for the AFI manifest: {device, vendor} and {subsystem, subsystem
   * vendor}.  Vendor 0x1D0F (Amazon) requires a device ID in 0xF000-0xF0FF. */
  `define CL_SH_ID0 32'hF042_1D0F
  `define CL_SH_ID1 32'h0001_1D0F
`endif
