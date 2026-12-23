/* cl_henry -- henry (the IP22 SoC around r9999) as an AWS F2 custom logic.
 *
 * Two clock domains:
 *   clk_main_a0 (250 MHz, shell) : everything the shell talks to -- the OCL
 *       control port, PCIS host DMA, DDR -- plus f2_ddr_mux and the DDR half
 *       of henry_f2_m00.
 *   w_henry_clk (MMCM off clk_main_a0, HENRY_CLK_MHZ) : all of henry -- the
 *       Ultra96 wrapper axi_is_the_worst_v1_0 (register file, henry_soc, the
 *       henry half of henry_f2_m00) unchanged apart from the HENRY_F2 swap.
 * Crossings: f2_axil_cdc (control registers) and the async FIFOs inside
 * henry_f2_m00 (memory).  Nothing else crosses.
 *
 * The host reaches DDR through PCIS (loading images, serving the staging
 * rings) and henry's registers through OCL, exactly the roles the ARM's DRAM
 * mapping and AXI-Lite port play on the Ultra96.
 */
`ifndef HENRY_CLK_MHZ
 `define HENRY_CLK_MHZ 100
`endif

module cl_henry
  #(parameter EN_DDR = 1,
    parameter EN_HBM = 0)
   (
`include "cl_ports.vh"
    );

`include "cl_henry_defines.vh"
/* the PCIe ids come only from the kit's cl_id_defines.vh: aws_build_dcp_from_cl.py
 * writes the AFI manifest from that file, so the CL must drive the same values */
`include "cl_id_defines.vh"

   // ---- henry clock: MMCM VCO = 250 MHz x 4 = 1 GHz, divided down ----
   /* CLKOUT0_DIVIDE_F moves in 1/8 steps: HENRY_MMCM_DIV names the divide exactly
    * (6.5 -> 153.8 MHz, 5.75 -> 173.9 MHz) when 1000/HENRY_CLK_MHZ is not one */
`ifdef HENRY_MMCM_DIV
   localparam real HENRY_DIV = `HENRY_MMCM_DIV;
`else
   localparam real HENRY_DIV = 1000.0 / `HENRY_CLK_MHZ;
`endif

   wire w_mmcm_clk, w_mmcm_fb, w_mmcm_locked, w_henry_clk;

   MMCME4_BASE #(.CLKIN1_PERIOD(4.0),
		 .DIVCLK_DIVIDE(1),
		 .CLKFBOUT_MULT_F(4.0),
		 .CLKOUT0_DIVIDE_F(HENRY_DIV))
   u_henry_mmcm
     (.CLKIN1(clk_main_a0),
      .CLKFBIN(w_mmcm_fb),
      .CLKFBOUT(w_mmcm_fb),
      .CLKFBOUTB(),
      .CLKOUT0(w_mmcm_clk),
      .CLKOUT0B(),
      .CLKOUT1(),
      .CLKOUT1B(),
      .CLKOUT2(),
      .CLKOUT2B(),
      .CLKOUT3(),
      .CLKOUT3B(),
      .CLKOUT4(),
      .CLKOUT5(),
      .CLKOUT6(),
      .LOCKED(w_mmcm_locked),
      .PWRDWN(1'b0),
      .RST(1'b0));

   BUFG u_henry_bufg (.I(w_mmcm_clk), .O(w_henry_clk));

   // ---- resets ----
   /* shell side: rst_main_n is already synchronous to clk_main_a0 */
   logic r_main_resetn;
   always_ff@(posedge clk_main_a0)
     begin
	r_main_resetn <= rst_main_n;
     end
   wire w_main_reset = ~r_main_resetn;

   /* henry side: held until the shell is out of reset AND the MMCM has locked.  Each
    * source gets its own synchronizer and the AND is taken after them: an AND in
    * front of one synchronizer could glitch into a stray reset pulse (report_cdc CDC-10) */
   (* ASYNC_REG = "TRUE" *) logic r_henry_rst_s1, r_henry_rst_s2;
   (* ASYNC_REG = "TRUE" *) logic r_henry_lock_s1, r_henry_lock_s2;
   logic r_henry_resetn;
   always_ff@(posedge w_henry_clk)
     begin
	r_henry_rst_s1 <= r_main_resetn;
	r_henry_rst_s2 <= r_henry_rst_s1;
	r_henry_lock_s1 <= w_mmcm_locked;
	r_henry_lock_s2 <= r_henry_lock_s1;
	r_henry_resetn <= r_henry_rst_s2 & r_henry_lock_s2;
     end

   // ---- control registers: OCL (shell clock) -> henry's register file ----
   wire [7:0]  w_s00_awaddr, w_s00_araddr;
   wire [2:0]  w_s00_awprot, w_s00_arprot;
   wire        w_s00_awvalid, w_s00_awready, w_s00_wvalid, w_s00_wready;
   wire [31:0] w_s00_wdata, w_s00_rdata;
   wire [3:0]  w_s00_wstrb;
   wire [1:0]  w_s00_bresp, w_s00_rresp;
   wire        w_s00_bvalid, w_s00_bready, w_s00_arvalid, w_s00_arready;
   wire        w_s00_rvalid, w_s00_rready;

   f2_axil_cdc #(.AW(8)) u_ocl_cdc
     (.s_clk(clk_main_a0),
      .s_reset(w_main_reset),
      .s_awaddr(ocl_cl_awaddr),
      .s_awvalid(ocl_cl_awvalid),
      .s_awready(cl_ocl_awready),
      .s_wdata(ocl_cl_wdata),
      .s_wstrb(ocl_cl_wstrb),
      .s_wvalid(ocl_cl_wvalid),
      .s_wready(cl_ocl_wready),
      .s_bresp(cl_ocl_bresp),
      .s_bvalid(cl_ocl_bvalid),
      .s_bready(ocl_cl_bready),
      .s_araddr(ocl_cl_araddr),
      .s_arvalid(ocl_cl_arvalid),
      .s_arready(cl_ocl_arready),
      .s_rdata(cl_ocl_rdata),
      .s_rresp(cl_ocl_rresp),
      .s_rvalid(cl_ocl_rvalid),
      .s_rready(ocl_cl_rready),
      .m_clk(w_henry_clk),
      .m_reset(~r_henry_resetn),
      .m_awaddr(w_s00_awaddr),
      .m_awprot(w_s00_awprot),
      .m_awvalid(w_s00_awvalid),
      .m_awready(w_s00_awready),
      .m_wdata(w_s00_wdata),
      .m_wstrb(w_s00_wstrb),
      .m_wvalid(w_s00_wvalid),
      .m_wready(w_s00_wready),
      .m_bresp(w_s00_bresp),
      .m_bvalid(w_s00_bvalid),
      .m_bready(w_s00_bready),
      .m_araddr(w_s00_araddr),
      .m_arprot(w_s00_arprot),
      .m_arvalid(w_s00_arvalid),
      .m_arready(w_s00_arready),
      .m_rdata(w_s00_rdata),
      .m_rresp(w_s00_rresp),
      .m_rvalid(w_s00_rvalid),
      .m_rready(w_s00_rready));

   // ---- henry's memory master (shell-clock side) ----
   wire [15:0]  w_h_awid, w_h_arid, w_h_bid, w_h_rid;
   wire [63:0]  w_h_awaddr, w_h_araddr, w_h_wstrb;
   wire [7:0]   w_h_awlen, w_h_arlen;
   wire [2:0]   w_h_awsize, w_h_arsize;
   wire [1:0]   w_h_awburst, w_h_arburst, w_h_bresp, w_h_rresp;
   wire         w_h_awvalid, w_h_awready, w_h_wlast, w_h_wvalid, w_h_wready;
   wire         w_h_bvalid, w_h_bready, w_h_arvalid, w_h_arready;
   wire         w_h_rlast, w_h_rvalid, w_h_rready;
   wire [511:0] w_h_wdata, w_h_rdata;

   wire [5:0]   w_irq_tog;

   axi_is_the_worst_v1_0 #(.HENRY_CLK_MHZ(`HENRY_CLK_MHZ)) u_henry
     (.s00_axi_aclk(w_henry_clk),
      .s00_axi_aresetn(r_henry_resetn),
      .s00_axi_awaddr(w_s00_awaddr),
      .s00_axi_awprot(w_s00_awprot),
      .s00_axi_awvalid(w_s00_awvalid),
      .s00_axi_awready(w_s00_awready),
      .s00_axi_wdata(w_s00_wdata),
      .s00_axi_wstrb(w_s00_wstrb),
      .s00_axi_wvalid(w_s00_wvalid),
      .s00_axi_wready(w_s00_wready),
      .s00_axi_bresp(w_s00_bresp),
      .s00_axi_bvalid(w_s00_bvalid),
      .s00_axi_bready(w_s00_bready),
      .s00_axi_araddr(w_s00_araddr),
      .s00_axi_arprot(w_s00_arprot),
      .s00_axi_arvalid(w_s00_arvalid),
      .s00_axi_arready(w_s00_arready),
      .s00_axi_rdata(w_s00_rdata),
      .s00_axi_rresp(w_s00_rresp),
      .s00_axi_rvalid(w_s00_rvalid),
      .s00_axi_rready(w_s00_rready),
      /* the Ultra96 AXI master is replaced by henry_f2_m00 (HENRY_F2) */
      .m00_axi_init_axi_txn(1'b0),
      .m00_axi_txn_done(),
      .m00_axi_error(),
      .m00_axi_aclk(w_henry_clk),
      .m00_axi_aresetn(r_henry_resetn),
      .m00_axi_awid(),
      .m00_axi_awaddr(),
      .m00_axi_awlen(),
      .m00_axi_awsize(),
      .m00_axi_awburst(),
      .m00_axi_awlock(),
      .m00_axi_awcache(),
      .m00_axi_awprot(),
      .m00_axi_awqos(),
      .m00_axi_awuser(),
      .m00_axi_awvalid(),
      .m00_axi_awready(1'b0),
      .m00_axi_wdata(),
      .m00_axi_wstrb(),
      .m00_axi_wlast(),
      .m00_axi_wuser(),
      .m00_axi_wvalid(),
      .m00_axi_wready(1'b0),
      .m00_axi_bid('0),
      .m00_axi_bresp(2'd0),
      .m00_axi_buser('0),
      .m00_axi_bvalid(1'b0),
      .m00_axi_bready(),
      .m00_axi_arid(),
      .m00_axi_araddr(),
      .m00_axi_arlen(),
      .m00_axi_arsize(),
      .m00_axi_arburst(),
      .m00_axi_arlock(),
      .m00_axi_arcache(),
      .m00_axi_arprot(),
      .m00_axi_arqos(),
      .m00_axi_aruser(),
      .m00_axi_arvalid(),
      .m00_axi_arready(1'b0),
      .m00_axi_rid('0),
      .m00_axi_rdata('0),
      .m00_axi_rresp(2'd0),
      .m00_axi_rlast(1'b0),
      .m00_axi_ruser('0),
      .m00_axi_rvalid(1'b0),
      .m00_axi_rready(),
      .f2_ddr_clk(clk_main_a0),
      .f2_ddr_resetn(r_main_resetn),
      .f2_ddr_awid(w_h_awid),
      .f2_ddr_awaddr(w_h_awaddr),
      .f2_ddr_awlen(w_h_awlen),
      .f2_ddr_awsize(w_h_awsize),
      .f2_ddr_awburst(w_h_awburst),
      .f2_ddr_awvalid(w_h_awvalid),
      .f2_ddr_awready(w_h_awready),
      .f2_ddr_wdata(w_h_wdata),
      .f2_ddr_wstrb(w_h_wstrb),
      .f2_ddr_wlast(w_h_wlast),
      .f2_ddr_wvalid(w_h_wvalid),
      .f2_ddr_wready(w_h_wready),
      .f2_ddr_bid(w_h_bid),
      .f2_ddr_bresp(w_h_bresp),
      .f2_ddr_bvalid(w_h_bvalid),
      .f2_ddr_bready(w_h_bready),
      .f2_ddr_arid(w_h_arid),
      .f2_ddr_araddr(w_h_araddr),
      .f2_ddr_arlen(w_h_arlen),
      .f2_ddr_arsize(w_h_arsize),
      .f2_ddr_arburst(w_h_arburst),
      .f2_ddr_arvalid(w_h_arvalid),
      .f2_ddr_arready(w_h_arready),
      .f2_ddr_rid(w_h_rid),
      .f2_ddr_rdata(w_h_rdata),
      .f2_ddr_rresp(w_h_rresp),
      .f2_ddr_rlast(w_h_rlast),
      .f2_ddr_rvalid(w_h_rvalid),
      .f2_ddr_rready(w_h_rready),
      .f2_irq_tog(w_irq_tog));

   // ---- host interrupts: henry's event toggles -> shell req/ack (f2_irq.sv) ----
   /* held in reset until henry is out of reset (its toggles are then defined
    * and zero), synchronized into the shell clock */
   (* ASYNC_REG = "TRUE" *) logic r_henry_up_s1, r_henry_up_s2;
   always_ff@(posedge clk_main_a0)
     begin
	r_henry_up_s1 <= r_henry_resetn;
	r_henry_up_s2 <= r_henry_up_s1;
     end

   f2_irq_req #(.N(6)) u_irq
     (.clk(clk_main_a0),
      .reset(w_main_reset | ~r_henry_up_s2),
      .tog(w_irq_tog),
      .irq_req(cl_sh_apppf_irq_req),
      .irq_ack(sh_cl_apppf_irq_ack));

   // ---- host DMA (PCIS) + henry -> DDR ----
   wire [15:0]  w_d_awid, w_d_arid, w_d_bid, w_d_rid;
   wire [63:0]  w_d_awaddr, w_d_araddr, w_d_wstrb;
   wire [7:0]   w_d_awlen, w_d_arlen;
   wire [2:0]   w_d_awsize, w_d_arsize;
   wire [1:0]   w_d_awburst, w_d_arburst, w_d_bresp, w_d_rresp;
   wire         w_d_awvalid, w_d_awready, w_d_wlast, w_d_wvalid, w_d_wready;
   wire         w_d_bvalid, w_d_bready, w_d_arvalid, w_d_arready;
   wire         w_d_rlast, w_d_rvalid, w_d_rready;
   wire [511:0] w_d_wdata, w_d_rdata;

   f2_ddr_mux u_ddr_mux
     (.clk(clk_main_a0),
      .reset(w_main_reset),
      .s0_awid(sh_cl_dma_pcis_awid),
      .s0_awaddr(sh_cl_dma_pcis_awaddr),
      .s0_awlen(sh_cl_dma_pcis_awlen),
      .s0_awsize(sh_cl_dma_pcis_awsize),
      .s0_awburst(sh_cl_dma_pcis_awburst),
      .s0_awvalid(sh_cl_dma_pcis_awvalid),
      .s0_awready(cl_sh_dma_pcis_awready),
      .s0_wdata(sh_cl_dma_pcis_wdata),
      .s0_wstrb(sh_cl_dma_pcis_wstrb),
      .s0_wlast(sh_cl_dma_pcis_wlast),
      .s0_wvalid(sh_cl_dma_pcis_wvalid),
      .s0_wready(cl_sh_dma_pcis_wready),
      .s0_bid(cl_sh_dma_pcis_bid),
      .s0_bresp(cl_sh_dma_pcis_bresp),
      .s0_bvalid(cl_sh_dma_pcis_bvalid),
      .s0_bready(sh_cl_dma_pcis_bready),
      .s0_arid(sh_cl_dma_pcis_arid),
      .s0_araddr(sh_cl_dma_pcis_araddr),
      .s0_arlen(sh_cl_dma_pcis_arlen),
      .s0_arsize(sh_cl_dma_pcis_arsize),
      .s0_arburst(sh_cl_dma_pcis_arburst),
      .s0_arvalid(sh_cl_dma_pcis_arvalid),
      .s0_arready(cl_sh_dma_pcis_arready),
      .s0_rid(cl_sh_dma_pcis_rid),
      .s0_rdata(cl_sh_dma_pcis_rdata),
      .s0_rresp(cl_sh_dma_pcis_rresp),
      .s0_rlast(cl_sh_dma_pcis_rlast),
      .s0_rvalid(cl_sh_dma_pcis_rvalid),
      .s0_rready(sh_cl_dma_pcis_rready),
      .s1_awid(w_h_awid),
      .s1_awaddr(w_h_awaddr),
      .s1_awlen(w_h_awlen),
      .s1_awsize(w_h_awsize),
      .s1_awburst(w_h_awburst),
      .s1_awvalid(w_h_awvalid),
      .s1_awready(w_h_awready),
      .s1_wdata(w_h_wdata),
      .s1_wstrb(w_h_wstrb),
      .s1_wlast(w_h_wlast),
      .s1_wvalid(w_h_wvalid),
      .s1_wready(w_h_wready),
      .s1_bid(w_h_bid),
      .s1_bresp(w_h_bresp),
      .s1_bvalid(w_h_bvalid),
      .s1_bready(w_h_bready),
      .s1_arid(w_h_arid),
      .s1_araddr(w_h_araddr),
      .s1_arlen(w_h_arlen),
      .s1_arsize(w_h_arsize),
      .s1_arburst(w_h_arburst),
      .s1_arvalid(w_h_arvalid),
      .s1_arready(w_h_arready),
      .s1_rid(w_h_rid),
      .s1_rdata(w_h_rdata),
      .s1_rresp(w_h_rresp),
      .s1_rlast(w_h_rlast),
      .s1_rvalid(w_h_rvalid),
      .s1_rready(w_h_rready),
      .m_awid(w_d_awid),
      .m_awaddr(w_d_awaddr),
      .m_awlen(w_d_awlen),
      .m_awsize(w_d_awsize),
      .m_awburst(w_d_awburst),
      .m_awvalid(w_d_awvalid),
      .m_awready(w_d_awready),
      .m_wdata(w_d_wdata),
      .m_wstrb(w_d_wstrb),
      .m_wlast(w_d_wlast),
      .m_wvalid(w_d_wvalid),
      .m_wready(w_d_wready),
      .m_bid(w_d_bid),
      .m_bresp(w_d_bresp),
      .m_bvalid(w_d_bvalid),
      .m_bready(w_d_bready),
      .m_arid(w_d_arid),
      .m_araddr(w_d_araddr),
      .m_arlen(w_d_arlen),
      .m_arsize(w_d_arsize),
      .m_arburst(w_d_arburst),
      .m_arvalid(w_d_arvalid),
      .m_arready(w_d_arready),
      .m_rid(w_d_rid),
      .m_rdata(w_d_rdata),
      .m_rresp(w_d_rresp),
      .m_rlast(w_d_rlast),
      .m_rvalid(w_d_rvalid),
      .m_rready(w_d_rready));

   /* PCIS carries no write-full / read-full back-pressure of its own here */
   assign cl_sh_dma_wr_full = 1'b0;
   assign cl_sh_dma_rd_full = 1'b0;
   assign cl_sh_dma_pcis_ruser = 64'd0;

   /* the shell's DDR stat bus (the host initializes DDR through it), one
    * register stage each way */
   logic [7:0]  r_stat_addr;
   logic [31:0] r_stat_wdata, r_stat_rdata;
   logic        r_stat_wr, r_stat_rd, r_stat_ack;
   logic [7:0]  r_stat_int;
   wire         w_stat_ack;
   wire [31:0]  w_stat_rdata;
   wire [7:0]   w_stat_int;
   always_ff@(posedge clk_main_a0)
     begin
	r_stat_addr <= sh_cl_ddr_stat_addr;
	r_stat_wdata <= sh_cl_ddr_stat_wdata;
	r_stat_wr <= w_main_reset ? 1'b0 : sh_cl_ddr_stat_wr;
	r_stat_rd <= w_main_reset ? 1'b0 : sh_cl_ddr_stat_rd;
	r_stat_ack <= w_main_reset ? 1'b0 : w_stat_ack;
	r_stat_rdata <= w_stat_rdata;
	r_stat_int <= w_stat_int;
     end
   assign cl_sh_ddr_stat_ack = r_stat_ack;
   assign cl_sh_ddr_stat_rdata = r_stat_rdata;
   assign cl_sh_ddr_stat_int = r_stat_int;

   sh_ddr #(.DDR_PRESENT(EN_DDR))
   SH_DDR
     (.clk(clk_main_a0),
      .rst_n(r_main_resetn),
      .stat_clk(clk_main_a0),
      .stat_rst_n(r_main_resetn),
      .CLK_DIMM_DP(CLK_DIMM_DP),
      .CLK_DIMM_DN(CLK_DIMM_DN),
      .M_ACT_N(M_ACT_N),
      .M_MA(M_MA),
      .M_BA(M_BA),
      .M_BG(M_BG),
      .M_CKE(M_CKE),
      .M_ODT(M_ODT),
      .M_CS_N(M_CS_N),
      .M_CLK_DN(M_CLK_DN),
      .M_CLK_DP(M_CLK_DP),
      .M_PAR(M_PAR),
      .M_DQ(M_DQ),
      .M_ECC(M_ECC),
      .M_DQS_DP(M_DQS_DP),
      .M_DQS_DN(M_DQS_DN),
      .cl_RST_DIMM_N(RST_DIMM_N),
      .cl_sh_ddr_axi_awid(w_d_awid),
      .cl_sh_ddr_axi_awaddr(w_d_awaddr),
      .cl_sh_ddr_axi_awlen(w_d_awlen),
      .cl_sh_ddr_axi_awsize(w_d_awsize),
      .cl_sh_ddr_axi_awvalid(w_d_awvalid),
      .cl_sh_ddr_axi_awburst(w_d_awburst),
      .cl_sh_ddr_axi_awuser(1'b0),
      .cl_sh_ddr_axi_awready(w_d_awready),
      .cl_sh_ddr_axi_wdata(w_d_wdata),
      .cl_sh_ddr_axi_wstrb(w_d_wstrb),
      .cl_sh_ddr_axi_wlast(w_d_wlast),
      .cl_sh_ddr_axi_wvalid(w_d_wvalid),
      .cl_sh_ddr_axi_wready(w_d_wready),
      .cl_sh_ddr_axi_bid(w_d_bid),
      .cl_sh_ddr_axi_bresp(w_d_bresp),
      .cl_sh_ddr_axi_bvalid(w_d_bvalid),
      .cl_sh_ddr_axi_bready(w_d_bready),
      .cl_sh_ddr_axi_arid(w_d_arid),
      .cl_sh_ddr_axi_araddr(w_d_araddr),
      .cl_sh_ddr_axi_arlen(w_d_arlen),
      .cl_sh_ddr_axi_arsize(w_d_arsize),
      .cl_sh_ddr_axi_arvalid(w_d_arvalid),
      .cl_sh_ddr_axi_arburst(w_d_arburst),
      .cl_sh_ddr_axi_aruser(1'b0),
      .cl_sh_ddr_axi_arready(w_d_arready),
      .cl_sh_ddr_axi_rid(w_d_rid),
      .cl_sh_ddr_axi_rdata(w_d_rdata),
      .cl_sh_ddr_axi_rresp(w_d_rresp),
      .cl_sh_ddr_axi_rlast(w_d_rlast),
      .cl_sh_ddr_axi_rvalid(w_d_rvalid),
      .cl_sh_ddr_axi_rready(w_d_rready),
      .sh_ddr_stat_bus_addr(r_stat_addr),
      .sh_ddr_stat_bus_wdata(r_stat_wdata),
      .sh_ddr_stat_bus_wr(r_stat_wr),
      .sh_ddr_stat_bus_rd(r_stat_rd),
      .sh_ddr_stat_bus_ack(w_stat_ack),
      .sh_ddr_stat_bus_rdata(w_stat_rdata),
      .ddr_sh_stat_int(w_stat_int),
      .sh_cl_ddr_is_ready());

   // ---- shell housekeeping ----
   assign cl_sh_id0 = `CL_SH_ID0;
   assign cl_sh_id1 = `CL_SH_ID1;
   assign cl_sh_status0 = 32'd0;
   assign cl_sh_status1 = 32'd0;
   assign cl_sh_status2 = 32'd0;
   assign cl_sh_status_vled = 16'd0;

   /* interfaces henry does not use (yet), tied off with the shell's own templates */
`include "unused_flr_template.inc"
`include "unused_pcim_template.inc"
`include "unused_cl_sda_template.inc"

   assign tdo = 1'b0;
   assign {hbm_apb_paddr_1, hbm_apb_pprot_1, hbm_apb_psel_1, hbm_apb_penable_1,
	   hbm_apb_pwrite_1, hbm_apb_pwdata_1, hbm_apb_pstrb_1, hbm_apb_pready_1,
	   hbm_apb_prdata_1, hbm_apb_pslverr_1,
	   hbm_apb_paddr_0, hbm_apb_pprot_0, hbm_apb_psel_0, hbm_apb_penable_0,
	   hbm_apb_pwrite_0, hbm_apb_pwdata_0, hbm_apb_pstrb_0, hbm_apb_pready_0,
	   hbm_apb_prdata_0, hbm_apb_pslverr_0} = '0;
   assign {PCIE_EP_TXP, PCIE_EP_TXN, PCIE_RP_PERSTN, PCIE_RP_TXP, PCIE_RP_TXN} = '0;

endmodule // cl_henry
