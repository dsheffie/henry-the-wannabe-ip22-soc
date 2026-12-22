/* henry_f2_m00 -- henry's memory master for the AWS F2 build.
 *
 * On the Ultra96 build axi_is_the_worst_v1_0_M00_AXI runs on henry's clock and
 * talks AXI straight to the PS.  On F2 henry has its own clock (an MMCM off
 * clk_main_a0) while DDR lives on the shell's 250 MHz clk_main_a0, so this
 * module splits the master in two:
 *
 *   henry clock : f2_lane x2 -- the same request contract, PA fold, bounds
 *                 poisoning, cross-lane hazard check and counters as axi_lane,
 *                 but an accepted request goes into an async FIFO instead of
 *                 onto AXI.
 *   ddr clock   : f2_far_lane x2 -- pop a request, issue it to DDR as ONE
 *                 512-bit AXI4 beat (64B aligned; a 16B access uses its 16B
 *                 slot of the beat), push the response back.
 *
 * Each lane still has one request outstanding, so the FIFOs never hold more
 * than one entry; they are just the standard way to move a wide word across.
 *
 * Lanes take only the hard reset.  rv_reset (the soft core reset) can arrive
 * with a request in flight; resetting the lane then would strand its response
 * in the FIFO for the next request to pick up.  So a lane always finishes what
 * it started.  The counters and the sgi_mode sample still follow rv_reset, as
 * on the Ultra96 master.
 */
module henry_f2_m00
  (input  logic          clk,             // henry clock
   input  logic          resetn,          // henry hard reset (active low)
   input  logic          rv_reset,        // soft core reset (counters + sgi_mode only)
   input  logic [31:0]   baseaddr,
   input  logic [31:0]   addrmask,
   input  logic [35:0]   cpuaddr,
   output logic [63:0]   txn_cnt,
   output logic [63:0]   txn_lat,
   output logic [127:0]  load_data,
   output logic [3:0]    state,
   output logic [31:0]   last_addr,
   output logic [31:0]   last_data,
   output logic [63:0]   axi_reads,
   output logic [63:0]   axi_writes,
   output logic          axi_busy,
   input  logic [127:0]  mem_req_store_data,
   input  logic          mem_req_valid,
   input  logic [4:0]    mem_opcode,
   input  logic [15:0]   mem_mask,
   output logic          mem_rsp_valid,
   output logic          mem_rsp_bad,
   output logic          mem_req_gnt,
   input  logic [1:0]    mem_req_tag,
   output logic [1:0]    mem_rsp_tag,
   input  logic          mem2_req_valid,
   input  logic [35:0]   mem2_req_addr,
   input  logic [4:0]    mem2_opcode,
   input  logic [15:0]   mem2_mask,
   input  logic [511:0]  mem2_req_store_data,
   output logic          mem2_rsp_valid,
   output logic          mem2_rsp_bad,
   output logic [511:0]  mem2_load_data,
   input  logic          sgi_mode,
   // ---- DDR side: shell clock, AXI4 512-bit master ----
   input  logic          ddr_clk,
   input  logic          ddr_resetn,
   output logic [15:0]   m_axi_awid,
   output logic [63:0]   m_axi_awaddr,
   output logic [7:0]    m_axi_awlen,
   output logic [2:0]    m_axi_awsize,
   output logic [1:0]    m_axi_awburst,
   output logic          m_axi_awvalid,
   input  logic          m_axi_awready,
   output logic [511:0]  m_axi_wdata,
   output logic [63:0]   m_axi_wstrb,
   output logic          m_axi_wlast,
   output logic          m_axi_wvalid,
   input  logic          m_axi_wready,
   input  logic [15:0]   m_axi_bid,
   input  logic [1:0]    m_axi_bresp,
   input  logic          m_axi_bvalid,
   output logic          m_axi_bready,
   output logic [15:0]   m_axi_arid,
   output logic [63:0]   m_axi_araddr,
   output logic [7:0]    m_axi_arlen,
   output logic [2:0]    m_axi_arsize,
   output logic [1:0]    m_axi_arburst,
   output logic          m_axi_arvalid,
   input  logic          m_axi_arready,
   input  logic [15:0]   m_axi_rid,
   input  logic [511:0]  m_axi_rdata,
   input  logic [1:0]    m_axi_rresp,
   input  logic          m_axi_rlast,
   input  logic          m_axi_rvalid,
   output logic          m_axi_rready
   );

   localparam REQ_W = 1 + 26 + 64 + 512;   // {is_wr, line addr[31:6], strobes, data}

   wire w_hard_reset = ~resetn;
   wire w_reset = w_hard_reset | rv_reset;

   logic r_sgi_mode;
   always_ff@(posedge clk)
     begin
	r_sgi_mode <= w_reset ? 1'b0 : sgi_mode;
     end

   // ---- henry-clock lanes ----
   wire        w_busy0, w_busy1, w_wr0, w_wr1, w_acc0, w_acc_wr0;
   wire [25:0] w_line0, w_line1, w_acc_line0;
   wire        w_rd_pulse0, w_rd_pulse1, w_wr_pulse0, w_wr_pulse1;
   wire [3:0]  w_state0, w_state1;
   wire [511:0] w_rsp_data0;
   wire [31:0] w_last_addr0, w_last_addr1;
   wire        w_q_full0, w_q_full1, w_q_push0, w_q_push1;
   wire [REQ_W-1:0] w_q_din0, w_q_din1;
   wire        w_r_empty0, w_r_empty1, w_r_pop0, w_r_pop1;
   wire [511:0] w_r_dout0, w_r_dout1;

   f2_lane #(.BURST(0)) lane0
     (.clk(clk),
      .reset(w_hard_reset),
      .sgi_mode(r_sgi_mode),
      .baseaddr(baseaddr),
      .addrmask(addrmask),
      .req_valid(mem_req_valid),
      .req_addr(cpuaddr),
      .req_opcode(mem_opcode),
      .req_mask(mem_mask),
      .req_store_data({384'd0, mem_req_store_data}),
      .other_busy(w_busy1),
      .other_wr(w_wr1),
      .other_line(w_line1),
      .other_acc(1'b0),
      .other_acc_wr(1'b0),
      .other_acc_line(26'd0),
      .busy(w_busy0),
      .wr(w_wr0),
      .line(w_line0),
      .acc(w_acc0),
      .acc_wr(w_acc_wr0),
      .acc_line(w_acc_line0),
      .rsp_valid(mem_rsp_valid),
      .rsp_bad(mem_rsp_bad),
      .rsp_data(w_rsp_data0),
      .q_full(w_q_full0),
      .q_push(w_q_push0),
      .q_din(w_q_din0),
      .r_empty(w_r_empty0),
      .r_pop(w_r_pop0),
      .r_dout(w_r_dout0),
      .rd_pulse(w_rd_pulse0),
      .wr_pulse(w_wr_pulse0),
      .state(w_state0),
      .last_addr(w_last_addr0));

   f2_lane #(.BURST(1)) lane1
     (.clk(clk),
      .reset(w_hard_reset),
      .sgi_mode(r_sgi_mode),
      .baseaddr(baseaddr),
      .addrmask(addrmask),
      .req_valid(mem2_req_valid),
      .req_addr(mem2_req_addr),
      .req_opcode(mem2_opcode),
      .req_mask(mem2_mask),
      .req_store_data(mem2_req_store_data),
      .other_busy(w_busy0),
      .other_wr(w_wr0),
      .other_line(w_line0),
      .other_acc(w_acc0),
      .other_acc_wr(w_acc_wr0),
      .other_acc_line(w_acc_line0),
      .busy(w_busy1),
      .wr(w_wr1),
      .line(w_line1),
      .acc(),
      .acc_wr(),
      .acc_line(),
      .rsp_valid(mem2_rsp_valid),
      .rsp_bad(mem2_rsp_bad),
      .rsp_data(mem2_load_data),
      .q_full(w_q_full1),
      .q_push(w_q_push1),
      .q_din(w_q_din1),
      .r_empty(w_r_empty1),
      .r_pop(w_r_pop1),
      .r_dout(w_r_dout1),
      .rd_pulse(w_rd_pulse1),
      .wr_pulse(w_wr_pulse1),
      .state(w_state1),
      .last_addr(w_last_addr1));

   // ---- lane-0 compatibility outputs + counters (as axi_is_the_worst_v1_0_M00_AXI) ----
   logic [1:0]  r_tag;
   logic	r_mem_req_gnt;
   logic [63:0] r_axi_reads, r_axi_writes, r_cnt, r_lat;
   always_ff@(posedge clk)
     begin
	if(w_reset)
	  begin
	     r_tag <= 2'd0;
	     r_mem_req_gnt <= 1'b0;
	     r_axi_reads <= 64'd0;
	     r_axi_writes <= 64'd0;
	     r_cnt <= 64'd0;
	     r_lat <= 64'd0;
	  end
	else
	  begin
	     r_mem_req_gnt <= w_acc0;
	     if(w_acc0)
	       begin
		  r_tag <= mem_req_tag;
	       end
	     r_axi_reads <= r_axi_reads + {63'd0, w_rd_pulse0} + {63'd0, w_rd_pulse1};
	     r_axi_writes <= r_axi_writes + {63'd0, w_wr_pulse0} + {63'd0, w_wr_pulse1};
	     r_cnt <= r_cnt + 64'd1;
	     if((w_state0 == 4'd0) & (w_state1 == 4'd0))
	       begin
		  r_lat <= r_lat + 64'd1;
	       end
	  end
     end // always_ff@ (posedge clk)
   assign mem_rsp_tag = r_tag;
   assign mem_req_gnt = r_mem_req_gnt;
   assign axi_reads = r_axi_reads;
   assign axi_writes = r_axi_writes;
   assign txn_cnt = r_cnt;
   assign txn_lat = r_lat;
   assign axi_busy = w_busy0 | w_busy1;
   assign state = w_state0;
   assign load_data = w_rsp_data0[127:0];
   assign last_addr = w_last_addr0;
   assign last_data = w_rsp_data0[31:0];

   // ---- clock crossing: one request FIFO and one response FIFO per lane ----
   wire        w_ddr_reset = ~ddr_resetn;
   wire        w_far_q_empty0, w_far_q_empty1, w_far_q_pop0, w_far_q_pop1;
   wire [REQ_W-1:0] w_far_q_dout0, w_far_q_dout1;
   wire        w_far_r_push0, w_far_r_push1;
   wire [511:0] w_far_r_din0, w_far_r_din1;

   f2_async_fifo #(.W(REQ_W)) u_req0
     (.wr_clk(clk), .wr_reset(w_hard_reset), .wr_en(w_q_push0), .din(w_q_din0), .full(w_q_full0),
      .rd_clk(ddr_clk), .rd_en(w_far_q_pop0), .dout(w_far_q_dout0), .empty(w_far_q_empty0));
   f2_async_fifo #(.W(REQ_W)) u_req1
     (.wr_clk(clk), .wr_reset(w_hard_reset), .wr_en(w_q_push1), .din(w_q_din1), .full(w_q_full1),
      .rd_clk(ddr_clk), .rd_en(w_far_q_pop1), .dout(w_far_q_dout1), .empty(w_far_q_empty1));
   f2_async_fifo #(.W(512)) u_rsp0
     (.wr_clk(ddr_clk), .wr_reset(w_ddr_reset), .wr_en(w_far_r_push0), .din(w_far_r_din0), .full(),
      .rd_clk(clk), .rd_en(w_r_pop0), .dout(w_r_dout0), .empty(w_r_empty0));
   f2_async_fifo #(.W(512)) u_rsp1
     (.wr_clk(ddr_clk), .wr_reset(w_ddr_reset), .wr_en(w_far_r_push1), .din(w_far_r_din1), .full(),
      .rd_clk(clk), .rd_en(w_r_pop1), .dout(w_r_dout1), .empty(w_r_empty1));

   // ---- DDR-clock engines ----
   wire        w_ar_valid0, w_ar_valid1, w_aw_valid0, w_aw_valid1, w_w_valid0, w_w_valid1;
   wire [25:0] w_ar_line0, w_ar_line1, w_aw_line0, w_aw_line1;
   wire [511:0] w_w_data0, w_w_data1;
   wire [63:0] w_w_strb0, w_w_strb1;

   /* channel ownership: one AR in flight across lanes at a time, and the write
    * channel belongs to one lane from its AW until its (single) W beat, so W
    * data always follows AW order */
   logic       r_ar_lock, r_ar_own, r_aw_lock, r_aw_own, r_w_busy, r_w_own;
   wire        w_ar_sel = r_ar_lock ? r_ar_own : (w_ar_valid0 ? 1'b0 : 1'b1);
   wire        w_aw_sel = r_aw_lock ? r_aw_own : (w_aw_valid0 ? 1'b0 : 1'b1);

   assign m_axi_arvalid = w_ar_sel ? w_ar_valid1 : w_ar_valid0;
   assign m_axi_araddr  = {32'd0, (w_ar_sel ? w_ar_line1 : w_ar_line0), 6'd0};
   assign m_axi_arid    = {15'd0, w_ar_sel};
   wire   w_ar_fire     = m_axi_arvalid & m_axi_arready;
   assign m_axi_awvalid = ~r_w_busy & (w_aw_sel ? w_aw_valid1 : w_aw_valid0);
   assign m_axi_awaddr  = {32'd0, (w_aw_sel ? w_aw_line1 : w_aw_line0), 6'd0};
   assign m_axi_awid    = {15'd0, w_aw_sel};
   wire   w_aw_fire     = m_axi_awvalid & m_axi_awready;
   assign m_axi_wvalid  = r_w_busy & (r_w_own ? w_w_valid1 : w_w_valid0);
   assign m_axi_wdata   = r_w_own ? w_w_data1 : w_w_data0;
   assign m_axi_wstrb   = r_w_own ? w_w_strb1 : w_w_strb0;
   assign m_axi_wlast   = 1'b1;
   wire   w_w_fire      = m_axi_wvalid & m_axi_wready;
   assign m_axi_rready  = 1'b1;    /* each lane is waiting for its data when it arrives */
   assign m_axi_bready  = 1'b1;
   assign m_axi_arlen   = 8'd0;
   assign m_axi_awlen   = 8'd0;
   assign m_axi_arsize  = 3'd6;    /* one 64-byte beat */
   assign m_axi_awsize  = 3'd6;
   assign m_axi_arburst = 2'b01;
   assign m_axi_awburst = 2'b01;

   always_ff@(posedge ddr_clk)
     begin
	if(w_ddr_reset)
	  begin
	     r_ar_lock <= 1'b0;
	     r_ar_own <= 1'b0;
	     r_aw_lock <= 1'b0;
	     r_aw_own <= 1'b0;
	     r_w_busy <= 1'b0;
	     r_w_own <= 1'b0;
	  end
	else
	  begin
	     r_ar_lock <= m_axi_arvalid & ~m_axi_arready;
	     r_ar_own <= w_ar_sel;
	     r_aw_lock <= m_axi_awvalid & ~m_axi_awready;
	     r_aw_own <= w_aw_sel;
	     if(w_aw_fire)
	       begin
		  r_w_busy <= 1'b1;
		  r_w_own <= w_aw_sel;
	       end
	     else if(w_w_fire)
	       begin
		  r_w_busy <= 1'b0;
	       end
	  end
     end // always_ff@ (posedge ddr_clk)

   f2_far_lane far0
     (.clk(ddr_clk),
      .reset(w_ddr_reset),
      .q_empty(w_far_q_empty0),
      .q_pop(w_far_q_pop0),
      .q_dout(w_far_q_dout0),
      .r_push(w_far_r_push0),
      .r_din(w_far_r_din0),
      .ar_valid(w_ar_valid0),
      .ar_line(w_ar_line0),
      .ar_fire(w_ar_fire & (w_ar_sel == 1'b0)),
      .aw_valid(w_aw_valid0),
      .aw_line(w_aw_line0),
      .aw_fire(w_aw_fire & (w_aw_sel == 1'b0)),
      .w_valid(w_w_valid0),
      .w_data(w_w_data0),
      .w_strb(w_w_strb0),
      .w_fire(w_w_fire & (r_w_own == 1'b0)),
      .r_valid(m_axi_rvalid & (m_axi_rid[0] == 1'b0)),
      .r_data(m_axi_rdata),
      .b_valid(m_axi_bvalid & (m_axi_bid[0] == 1'b0)));

   f2_far_lane far1
     (.clk(ddr_clk),
      .reset(w_ddr_reset),
      .q_empty(w_far_q_empty1),
      .q_pop(w_far_q_pop1),
      .q_dout(w_far_q_dout1),
      .r_push(w_far_r_push1),
      .r_din(w_far_r_din1),
      .ar_valid(w_ar_valid1),
      .ar_line(w_ar_line1),
      .ar_fire(w_ar_fire & (w_ar_sel == 1'b1)),
      .aw_valid(w_aw_valid1),
      .aw_line(w_aw_line1),
      .aw_fire(w_aw_fire & (w_aw_sel == 1'b1)),
      .w_valid(w_w_valid1),
      .w_data(w_w_data1),
      .w_strb(w_w_strb1),
      .w_fire(w_w_fire & (r_w_own == 1'b1)),
      .r_valid(m_axi_rvalid & (m_axi_rid[0] == 1'b1)),
      .r_data(m_axi_rdata),
      .b_valid(m_axi_bvalid & (m_axi_bid[0] == 1'b1)));

endmodule // henry_f2_m00

/* f2_lane -- henry-clock half of one lane.  The request side is axi_lane's:
 * the requester holds req_valid until rsp_valid, then drops it for at least a
 * cycle (WAIT) before the next request, and a request is not accepted while the
 * OTHER lane has an access in flight (or is accepting one this cycle) to the
 * same 64B line with either access a write.  Opcodes 4/7 = 16B read/masked
 * write; 5/6 = 64B read/write (BURST lane only). */
module f2_lane #(parameter BURST = 1)
  (input  logic          clk,
   input  logic          reset,
   input  logic          sgi_mode,
   input  logic [31:0]   baseaddr,
   input  logic [31:0]   addrmask,
   input  logic          req_valid,
   input  logic [35:0]   req_addr,
   input  logic [4:0]    req_opcode,
   input  logic [15:0]   req_mask,
   input  logic [511:0]  req_store_data,
   input  logic          other_busy,
   input  logic          other_wr,
   input  logic [25:0]   other_line,
   input  logic          other_acc,
   input  logic          other_acc_wr,
   input  logic [25:0]   other_acc_line,
   output logic          busy,
   output logic          wr,
   output logic [25:0]   line,
   output logic          acc,
   output logic          acc_wr,
   output logic [25:0]   acc_line,
   output logic          rsp_valid,
   output logic          rsp_bad,
   output logic [511:0]  rsp_data,
   input  logic          q_full,
   output logic          q_push,
   output logic [602:0]  q_din,
   input  logic          r_empty,
   output logic          r_pop,
   input  logic [511:0]  r_dout,
   output logic          rd_pulse,
   output logic          wr_pulse,
   output logic [3:0]    state,
   output logic [31:0]   last_addr);

   /* state codes match axi_lane's so the debug readback reads the same */
   localparam IDLE = 4'd0;
   localparam RD   = 4'd2;   // read issued, waiting for its data
   localparam WB   = 4'd5;   // write issued, waiting for its response
   localparam BAD  = 4'd6;
   localparam WAIT = 4'd7;

   logic [3:0]   r_state, n_state;
   logic [31:0]  r_addr, n_addr;
   logic         r_is_wr, n_is_wr;
   logic         r_burst, n_burst;
   logic [4:0]   r_ticks, n_ticks;
   logic         r_rsp_valid, n_rsp_valid;
   logic         r_rsp_bad, n_rsp_bad;
   logic [511:0] r_data, n_data;
   logic         t_acc, t_rd_pulse, t_wr_pulse, t_push, t_pop;
   logic [63:0]  t_strb;

   /* IP22 sgi_mode PA fold, exactly as axi_lane does it */
   logic [35:0]  t_cpuaddr;
   always_comb
     begin
	t_cpuaddr = req_addr;
	if(sgi_mode)
	  begin
	     if((req_addr <= 36'h17ffffff) & (req_addr >= 36'h08000000))
	       begin
		  t_cpuaddr = {8'd0, req_addr[27:0]};
	       end
	     else if((req_addr <= 36'h1fffffff) & (req_addr >= 36'h1f000000))
	       begin
		  t_cpuaddr = {12'd16, req_addr[23:0]};
	       end
	  end
     end // always_comb

   wire [31:0] w_axi_addr = baseaddr + t_cpuaddr[31:0];
   wire        w_bad_addr = (t_cpuaddr > {4'd0, addrmask});
   wire        w_is_burst = (BURST != 0) & ((req_opcode == 5'd5) | (req_opcode == 5'd6));
   wire        w_rd = req_valid & ((req_opcode == 5'd4) | ((BURST != 0) & (req_opcode == 5'd5)));
   wire        w_wr = req_valid & ((req_opcode == 5'd7) | ((BURST != 0) & (req_opcode == 5'd6)));
   wire [25:0] w_req_line = w_axi_addr[31:6];
   wire [1:0]  w_slot = w_axi_addr[5:4];
   wire        w_same_busy = other_busy & (other_line == w_req_line) & (other_wr | w_wr);
   wire        w_same_acc = other_acc & (other_acc_line == w_req_line) & (other_acc_wr | w_wr);
   wire        w_hazard = w_same_busy | w_same_acc;

   /* a 16B access sits in its 16B slot of the 64B beat */
   always_comb
     begin
	t_strb = w_slot == 2'd0 ? {48'd0, req_mask} :
		 w_slot == 2'd1 ? {32'd0, req_mask, 16'd0} :
		 w_slot == 2'd2 ? {16'd0, req_mask, 32'd0} :
		 {req_mask, 48'd0};
	if(w_is_burst)
	  begin
	     t_strb = {64{1'b1}};
	  end
     end // always_comb

   assign q_din = {w_wr, w_req_line, t_strb,
		   (w_is_burst ? req_store_data : {4{req_store_data[127:0]}})};
   assign q_push = t_push;
   assign r_pop = t_pop;

   /* the slot a 16B read lands in (r_addr holds the request address) */
   wire [127:0] w_rd_slot = r_addr[5:4] == 2'd0 ? r_dout[127:0] :
			    r_addr[5:4] == 2'd1 ? r_dout[255:128] :
			    r_addr[5:4] == 2'd2 ? r_dout[383:256] :
			    r_dout[511:384];

   assign busy = (r_state != IDLE) & (r_state != WAIT);
   assign wr = r_is_wr;
   assign line = r_addr[31:6];
   assign acc = t_acc;
   assign acc_wr = w_wr;
   assign acc_line = w_req_line;
   assign rsp_valid = r_rsp_valid;
   assign rsp_bad = r_rsp_bad;
   assign rsp_data = r_data;
   assign rd_pulse = t_rd_pulse;
   assign wr_pulse = t_wr_pulse;
   assign state = r_state;
   assign last_addr = r_addr;

   always_comb
     begin
	n_state = r_state;
	n_addr = r_addr;
	n_is_wr = r_is_wr;
	n_burst = r_burst;
	n_ticks = r_ticks;
	n_data = r_data;
	n_rsp_valid = 1'b0;
	n_rsp_bad = 1'b0;
	t_acc = 1'b0;
	t_rd_pulse = 1'b0;
	t_wr_pulse = 1'b0;
	t_push = 1'b0;
	t_pop = 1'b0;
	case(r_state)
	  IDLE:
	    begin
	       if((w_rd | w_wr) & ~w_hazard & ~q_full)
		 begin
		    t_acc = 1'b1;
		    n_is_wr = w_wr;
		    n_burst = w_is_burst;
		    n_ticks = 5'd0;
		    if(w_bad_addr)
		      begin
			 n_addr = {w_axi_addr[31:4], w_wr ? 4'd1 : 4'd2};
			 n_state = BAD;
		      end
		    else
		      begin
			 n_addr = w_is_burst ? {w_axi_addr[31:6], 6'd0} : w_axi_addr;
			 n_state = w_wr ? WB : RD;
			 t_push = 1'b1;
			 t_rd_pulse = w_rd;
			 t_wr_pulse = w_wr;
		      end
		 end
	    end
	  RD:
	    begin
	       if(~r_empty)
		 begin
		    t_pop = 1'b1;
		    n_rsp_valid = 1'b1;
		    n_data = r_burst ? r_dout : {384'd0, w_rd_slot};
		    n_state = WAIT;
		 end
	    end
	  WB:
	    begin
	       if(~r_empty)
		 begin
		    t_pop = 1'b1;
		    n_rsp_valid = 1'b1;
		    n_state = WAIT;
		 end
	    end
	  BAD:
	    begin
	       /* out-of-range: answer bad after a short delay, and POISON a read
		* with 0xA5 (> addrmask, so a wild pointer chain keeps faulting
		* visibly) exactly as axi_lane does */
	       n_ticks = r_ticks + 5'd1;
	       if(r_ticks == 5'd16)
		 begin
		    n_rsp_valid = 1'b1;
		    n_rsp_bad = 1'b1;
		    if(~r_is_wr)
		      begin
			 n_data = {64{8'hA5}};
		      end
		    n_state = WAIT;
		 end
	    end
	  WAIT:
	    begin
	       n_state = req_valid ? WAIT : IDLE;
	    end
	  default:
	    begin
	       n_state = IDLE;
	    end
	endcase // case (r_state)
     end // always_comb

   always_ff@(posedge clk)
     begin
	if(reset)
	  begin
	     r_state <= IDLE;
	     r_addr <= 32'hdeadbee0;
	     r_is_wr <= 1'b0;
	     r_burst <= 1'b0;
	     r_ticks <= 5'd0;
	     r_rsp_valid <= 1'b0;
	     r_rsp_bad <= 1'b0;
	  end
	else
	  begin
	     r_state <= n_state;
	     r_addr <= n_addr;
	     r_is_wr <= n_is_wr;
	     r_burst <= n_burst;
	     r_ticks <= n_ticks;
	     r_rsp_valid <= n_rsp_valid;
	     r_rsp_bad <= n_rsp_bad;
	  end
	r_data <= n_data;
     end // always_ff@ (posedge clk)

endmodule // f2_lane

/* f2_far_lane -- DDR-clock half of one lane: pop a request, issue it as one
 * 512-bit AXI4 beat, push the read data (or a write acknowledgement) back. */
module f2_far_lane
  (input  logic          clk,
   input  logic          reset,
   input  logic          q_empty,
   output logic          q_pop,
   input  logic [602:0]  q_dout,
   output logic          r_push,
   output logic [511:0]  r_din,
   output logic          ar_valid,
   output logic [25:0]   ar_line,
   input  logic          ar_fire,
   output logic          aw_valid,
   output logic [25:0]   aw_line,
   input  logic          aw_fire,
   output logic          w_valid,
   output logic [511:0]  w_data,
   output logic [63:0]   w_strb,
   input  logic          w_fire,
   input  logic          r_valid,
   input  logic [511:0]  r_data,
   input  logic          b_valid);

   localparam IDLE = 3'd0;
   localparam AR   = 3'd1;
   localparam R    = 3'd2;
   localparam AW   = 3'd3;
   localparam W    = 3'd4;
   localparam B    = 3'd5;

   logic [2:0]   r_state, n_state;
   logic [25:0]  r_line, n_line;
   logic [63:0]  r_strb, n_strb;
   logic [511:0] r_wdata, n_wdata;
   logic         t_pop, t_push;
   logic [511:0] t_rsp;

   wire          w_q_wr = q_dout[602];

   assign q_pop = t_pop;
   assign r_push = t_push;
   assign r_din = t_rsp;
   assign ar_valid = (r_state == AR);
   assign ar_line = r_line;
   assign aw_valid = (r_state == AW);
   assign aw_line = r_line;
   assign w_valid = (r_state == W);
   assign w_data = r_wdata;
   assign w_strb = r_strb;

   /* one request outstanding per lane, so the response FIFO (depth 16) always
    * has room: R and B are accepted unconditionally (rready/bready tied high) */
   always_comb
     begin
	n_state = r_state;
	n_line = r_line;
	n_strb = r_strb;
	n_wdata = r_wdata;
	t_pop = 1'b0;
	t_push = 1'b0;
	t_rsp = r_data;
	case(r_state)
	  IDLE:
	    begin
	       if(~q_empty)
		 begin
		    t_pop = 1'b1;
		    n_line = q_dout[601:576];
		    n_strb = q_dout[575:512];
		    n_wdata = q_dout[511:0];
		    n_state = w_q_wr ? AW : AR;
		 end
	    end
	  AR:
	    begin
	       if(ar_fire)
		 begin
		    n_state = R;
		 end
	    end
	  R:
	    begin
	       if(r_valid)
		 begin
		    t_push = 1'b1;
		    n_state = IDLE;
		 end
	    end
	  AW:
	    begin
	       if(aw_fire)
		 begin
		    n_state = W;
		 end
	    end
	  W:
	    begin
	       if(w_fire)
		 begin
		    n_state = B;
		 end
	    end
	  B:
	    begin
	       if(b_valid)
		 begin
		    t_push = 1'b1;
		    t_rsp = 512'd0;
		    n_state = IDLE;
		 end
	    end
	  default:
	    begin
	       n_state = IDLE;
	    end
	endcase // case (r_state)
     end // always_comb

   always_ff@(posedge clk)
     begin
	if(reset)
	  begin
	     r_state <= IDLE;
	  end
	else
	  begin
	     r_state <= n_state;
	  end
	r_line <= n_line;
	r_strb <= n_strb;
	r_wdata <= n_wdata;
     end // always_ff@ (posedge clk)

endmodule // f2_far_lane
