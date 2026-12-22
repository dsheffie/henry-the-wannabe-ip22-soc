/* f2_ddr_mux -- two AXI4 masters (s0 = host DMA through PCIS, s1 = henry) onto
 * the one DDR port.  Deliberately simple: at most one read and one write
 * transaction in flight at a time, each owned by the master that issued it,
 * with its R beats / B response routed back to that owner.  IDs pass through
 * unchanged (one transaction at a time, so nothing needs them for routing).
 * Grants alternate when both masters want the same channel.  Reads and writes
 * are independent; henry keeps its own same-line write ordering (f2_lane), and
 * the host and henry coordinate through the staging-ring protocol, so the mux
 * needs no address ordering of its own. */
module f2_ddr_mux
  (input  logic          clk,
   input  logic          reset,
   // ---- master 0 ----
   input  logic [15:0]   s0_awid,
   input  logic [63:0]   s0_awaddr,
   input  logic [7:0]    s0_awlen,
   input  logic [2:0]    s0_awsize,
   input  logic [1:0]    s0_awburst,
   input  logic          s0_awvalid,
   output logic          s0_awready,
   input  logic [511:0]  s0_wdata,
   input  logic [63:0]   s0_wstrb,
   input  logic          s0_wlast,
   input  logic          s0_wvalid,
   output logic          s0_wready,
   output logic [15:0]   s0_bid,
   output logic [1:0]    s0_bresp,
   output logic          s0_bvalid,
   input  logic          s0_bready,
   input  logic [15:0]   s0_arid,
   input  logic [63:0]   s0_araddr,
   input  logic [7:0]    s0_arlen,
   input  logic [2:0]    s0_arsize,
   input  logic [1:0]    s0_arburst,
   input  logic          s0_arvalid,
   output logic          s0_arready,
   output logic [15:0]   s0_rid,
   output logic [511:0]  s0_rdata,
   output logic [1:0]    s0_rresp,
   output logic          s0_rlast,
   output logic          s0_rvalid,
   input  logic          s0_rready,
   // ---- master 1 ----
   input  logic [15:0]   s1_awid,
   input  logic [63:0]   s1_awaddr,
   input  logic [7:0]    s1_awlen,
   input  logic [2:0]    s1_awsize,
   input  logic [1:0]    s1_awburst,
   input  logic          s1_awvalid,
   output logic          s1_awready,
   input  logic [511:0]  s1_wdata,
   input  logic [63:0]   s1_wstrb,
   input  logic          s1_wlast,
   input  logic          s1_wvalid,
   output logic          s1_wready,
   output logic [15:0]   s1_bid,
   output logic [1:0]    s1_bresp,
   output logic          s1_bvalid,
   input  logic          s1_bready,
   input  logic [15:0]   s1_arid,
   input  logic [63:0]   s1_araddr,
   input  logic [7:0]    s1_arlen,
   input  logic [2:0]    s1_arsize,
   input  logic [1:0]    s1_arburst,
   input  logic          s1_arvalid,
   output logic          s1_arready,
   output logic [15:0]   s1_rid,
   output logic [511:0]  s1_rdata,
   output logic [1:0]    s1_rresp,
   output logic          s1_rlast,
   output logic          s1_rvalid,
   input  logic          s1_rready,
   // ---- DDR ----
   output logic [15:0]   m_awid,
   output logic [63:0]   m_awaddr,
   output logic [7:0]    m_awlen,
   output logic [2:0]    m_awsize,
   output logic [1:0]    m_awburst,
   output logic          m_awvalid,
   input  logic          m_awready,
   output logic [511:0]  m_wdata,
   output logic [63:0]   m_wstrb,
   output logic          m_wlast,
   output logic          m_wvalid,
   input  logic          m_wready,
   input  logic [15:0]   m_bid,
   input  logic [1:0]    m_bresp,
   input  logic          m_bvalid,
   output logic          m_bready,
   output logic [15:0]   m_arid,
   output logic [63:0]   m_araddr,
   output logic [7:0]    m_arlen,
   output logic [2:0]    m_arsize,
   output logic [1:0]    m_arburst,
   output logic          m_arvalid,
   input  logic          m_arready,
   input  logic [15:0]   m_rid,
   input  logic [511:0]  m_rdata,
   input  logic [1:0]    m_rresp,
   input  logic          m_rlast,
   input  logic          m_rvalid,
   output logic          m_rready);

   // ---- read channel ----
   logic r_rd_busy, n_rd_busy;   // an AR was accepted, its R beats are not all back
   logic r_rd_own, n_rd_own;     // owner of the read in flight / of the offered AR
   logic r_rd_lock, n_rd_lock;   // an AR is being offered and must stay with its owner
   logic r_rd_last, n_rd_last;   // master granted last (the other one goes first next)
   logic t_rd_sel;

   always_comb
     begin
	t_rd_sel = r_rd_lock ? r_rd_own :
		   (s0_arvalid & s1_arvalid) ? ~r_rd_last :
		   s1_arvalid;
     end

   assign m_arvalid = ~r_rd_busy & (t_rd_sel ? s1_arvalid : s0_arvalid);
   assign m_arid    = t_rd_sel ? s1_arid : s0_arid;
   assign m_araddr  = t_rd_sel ? s1_araddr : s0_araddr;
   assign m_arlen   = t_rd_sel ? s1_arlen : s0_arlen;
   assign m_arsize  = t_rd_sel ? s1_arsize : s0_arsize;
   assign m_arburst = t_rd_sel ? s1_arburst : s0_arburst;
   assign s0_arready = ~r_rd_busy & ~t_rd_sel & m_arready;
   assign s1_arready = ~r_rd_busy & t_rd_sel & m_arready;

   assign s0_rid = m_rid;
   assign s1_rid = m_rid;
   assign s0_rdata = m_rdata;
   assign s1_rdata = m_rdata;
   assign s0_rresp = m_rresp;
   assign s1_rresp = m_rresp;
   assign s0_rlast = m_rlast;
   assign s1_rlast = m_rlast;
   assign s0_rvalid = r_rd_busy & ~r_rd_own & m_rvalid;
   assign s1_rvalid = r_rd_busy & r_rd_own & m_rvalid;
   assign m_rready = r_rd_busy & (r_rd_own ? s1_rready : s0_rready);

   always_comb
     begin
	n_rd_busy = r_rd_busy;
	n_rd_own = r_rd_own;
	n_rd_lock = r_rd_lock;
	n_rd_last = r_rd_last;
	if(~r_rd_busy)
	  begin
	     n_rd_own = t_rd_sel;
	     n_rd_lock = m_arvalid & ~m_arready;
	     if(m_arvalid & m_arready)
	       begin
		  n_rd_busy = 1'b1;
		  n_rd_last = t_rd_sel;
	       end
	  end
	else if(m_rvalid & m_rready & m_rlast)
	  begin
	     n_rd_busy = 1'b0;
	  end
     end // always_comb

   // ---- write channel ----
   localparam W_IDLE = 2'd0;
   localparam W_DATA = 2'd1;   // AW accepted, moving W beats
   localparam W_RESP = 2'd2;   // last beat sent, waiting for B

   logic [1:0] r_wr_state, n_wr_state;
   logic r_wr_own, n_wr_own;
   logic r_wr_lock, n_wr_lock;
   logic r_wr_last, n_wr_last;
   logic t_wr_sel;

   always_comb
     begin
	t_wr_sel = r_wr_lock ? r_wr_own :
		   (s0_awvalid & s1_awvalid) ? ~r_wr_last :
		   s1_awvalid;
     end

   wire w_wr_idle = (r_wr_state == W_IDLE);
   assign m_awvalid = w_wr_idle & (t_wr_sel ? s1_awvalid : s0_awvalid);
   assign m_awid    = t_wr_sel ? s1_awid : s0_awid;
   assign m_awaddr  = t_wr_sel ? s1_awaddr : s0_awaddr;
   assign m_awlen   = t_wr_sel ? s1_awlen : s0_awlen;
   assign m_awsize  = t_wr_sel ? s1_awsize : s0_awsize;
   assign m_awburst = t_wr_sel ? s1_awburst : s0_awburst;
   assign s0_awready = w_wr_idle & ~t_wr_sel & m_awready;
   assign s1_awready = w_wr_idle & t_wr_sel & m_awready;

   wire w_wr_data = (r_wr_state == W_DATA);
   assign m_wvalid = w_wr_data & (r_wr_own ? s1_wvalid : s0_wvalid);
   assign m_wdata  = r_wr_own ? s1_wdata : s0_wdata;
   assign m_wstrb  = r_wr_own ? s1_wstrb : s0_wstrb;
   assign m_wlast  = r_wr_own ? s1_wlast : s0_wlast;
   assign s0_wready = w_wr_data & ~r_wr_own & m_wready;
   assign s1_wready = w_wr_data & r_wr_own & m_wready;

   wire w_wr_resp = (r_wr_state == W_RESP);
   assign s0_bid = m_bid;
   assign s1_bid = m_bid;
   assign s0_bresp = m_bresp;
   assign s1_bresp = m_bresp;
   assign s0_bvalid = w_wr_resp & ~r_wr_own & m_bvalid;
   assign s1_bvalid = w_wr_resp & r_wr_own & m_bvalid;
   assign m_bready = w_wr_resp & (r_wr_own ? s1_bready : s0_bready);

   always_comb
     begin
	n_wr_state = r_wr_state;
	n_wr_own = r_wr_own;
	n_wr_lock = r_wr_lock;
	n_wr_last = r_wr_last;
	case(r_wr_state)
	  W_IDLE:
	    begin
	       n_wr_own = t_wr_sel;
	       n_wr_lock = m_awvalid & ~m_awready;
	       if(m_awvalid & m_awready)
		 begin
		    n_wr_state = W_DATA;
		    n_wr_last = t_wr_sel;
		 end
	    end
	  W_DATA:
	    begin
	       if(m_wvalid & m_wready & m_wlast)
		 begin
		    n_wr_state = W_RESP;
		 end
	    end
	  W_RESP:
	    begin
	       if(m_bvalid & m_bready)
		 begin
		    n_wr_state = W_IDLE;
		 end
	    end
	  default:
	    begin
	       n_wr_state = W_IDLE;
	    end
	endcase // case (r_wr_state)
     end // always_comb

   always_ff@(posedge clk)
     begin
	if(reset)
	  begin
	     r_rd_busy <= 1'b0;
	     r_rd_own <= 1'b0;
	     r_rd_lock <= 1'b0;
	     r_rd_last <= 1'b0;
	     r_wr_state <= W_IDLE;
	     r_wr_own <= 1'b0;
	     r_wr_lock <= 1'b0;
	     r_wr_last <= 1'b0;
	  end
	else
	  begin
	     r_rd_busy <= n_rd_busy;
	     r_rd_own <= n_rd_own;
	     r_rd_lock <= n_rd_lock;
	     r_rd_last <= n_rd_last;
	     r_wr_state <= n_wr_state;
	     r_wr_own <= n_wr_own;
	     r_wr_lock <= n_wr_lock;
	     r_wr_last <= n_wr_last;
	  end
     end // always_ff@ (posedge clk)

endmodule // f2_ddr_mux
