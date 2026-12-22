/* f2_axil_cdc -- the host's AXI-Lite control port (OCL, shell clock) onto
 * henry's register file (AXI-Lite slave, henry clock), one transaction at a
 * time.  The shell side captures a whole read or write, flips r_req; the henry
 * side sees the flip through a 2-flop synchronizer, runs the transaction on its
 * own clock and flips r_ack back with the result.  The captured request and
 * result are held stable while the other side samples them (bundled data), so
 * only the toggles need synchronizers.  Register pokes are rare, so one at a
 * time is plenty. */
module f2_axil_cdc #(parameter AW = 8)
  (// ---- shell side (slave) ----
   input  logic          s_clk,
   input  logic          s_reset,
   input  logic [31:0]   s_awaddr,
   input  logic          s_awvalid,
   output logic          s_awready,
   input  logic [31:0]   s_wdata,
   input  logic [3:0]    s_wstrb,
   input  logic          s_wvalid,
   output logic          s_wready,
   output logic [1:0]    s_bresp,
   output logic          s_bvalid,
   input  logic          s_bready,
   input  logic [31:0]   s_araddr,
   input  logic          s_arvalid,
   output logic          s_arready,
   output logic [31:0]   s_rdata,
   output logic [1:0]    s_rresp,
   output logic          s_rvalid,
   input  logic          s_rready,
   // ---- henry side (master) ----
   input  logic          m_clk,
   input  logic          m_reset,
   output logic [AW-1:0] m_awaddr,
   output logic [2:0]    m_awprot,
   output logic          m_awvalid,
   input  logic          m_awready,
   output logic [31:0]   m_wdata,
   output logic [3:0]    m_wstrb,
   output logic          m_wvalid,
   input  logic          m_wready,
   input  logic [1:0]    m_bresp,
   input  logic          m_bvalid,
   output logic          m_bready,
   output logic [AW-1:0] m_araddr,
   output logic [2:0]    m_arprot,
   output logic          m_arvalid,
   input  logic          m_arready,
   input  logic [31:0]   m_rdata,
   input  logic [1:0]    m_rresp,
   input  logic          m_rvalid,
   output logic          m_rready);

   // ---- shell side ----
   localparam S_IDLE = 2'd0;
   localparam S_BUSY = 2'd1;
   localparam S_RSP  = 2'd2;

   logic [1:0]    r_s_state, n_s_state;
   logic          r_req, n_req;
   logic          r_is_wr, n_is_wr;
   logic [AW-1:0] r_addr, n_addr;
   logic [31:0]   r_wdata, n_wdata;
   logic [3:0]    r_wstrb, n_wstrb;
   logic [31:0]   r_s_rdata, n_s_rdata;
   logic [1:0]    r_s_resp, n_s_resp;
   (* ASYNC_REG = "TRUE" *) logic r_ack_s1, r_ack_s2;
   logic          t_aw_take, t_ar_take;

   /* filled in by the henry side and held until the next request */
   logic          r_ack;
   logic [31:0]   r_m_rdata;
   logic [1:0]    r_m_resp;

   assign s_awready = t_aw_take;
   assign s_wready = t_aw_take;
   assign s_arready = t_ar_take;
   assign s_bvalid = (r_s_state == S_RSP) & r_is_wr;
   assign s_bresp = r_s_resp;
   assign s_rvalid = (r_s_state == S_RSP) & ~r_is_wr;
   assign s_rdata = r_s_rdata;
   assign s_rresp = r_s_resp;

   always_comb
     begin
	n_s_state = r_s_state;
	n_req = r_req;
	n_is_wr = r_is_wr;
	n_addr = r_addr;
	n_wdata = r_wdata;
	n_wstrb = r_wstrb;
	n_s_rdata = r_s_rdata;
	n_s_resp = r_s_resp;
	t_aw_take = 1'b0;
	t_ar_take = 1'b0;
	case(r_s_state)
	  S_IDLE:
	    begin
	       if(s_awvalid & s_wvalid)
		 begin
		    t_aw_take = 1'b1;
		    n_is_wr = 1'b1;
		    n_addr = s_awaddr[AW-1:0];
		    n_wdata = s_wdata;
		    n_wstrb = s_wstrb;
		    n_req = ~r_req;
		    n_s_state = S_BUSY;
		 end
	       else if(s_arvalid)
		 begin
		    t_ar_take = 1'b1;
		    n_is_wr = 1'b0;
		    n_addr = s_araddr[AW-1:0];
		    n_req = ~r_req;
		    n_s_state = S_BUSY;
		 end
	    end
	  S_BUSY:
	    begin
	       if(r_ack_s2 == r_req)
		 begin
		    n_s_rdata = r_m_rdata;
		    n_s_resp = r_m_resp;
		    n_s_state = S_RSP;
		 end
	    end
	  S_RSP:
	    begin
	       if((r_is_wr & s_bready) | (~r_is_wr & s_rready))
		 begin
		    n_s_state = S_IDLE;
		 end
	    end
	  default:
	    begin
	       n_s_state = S_IDLE;
	    end
	endcase // case (r_s_state)
     end // always_comb

   always_ff@(posedge s_clk)
     begin
	if(s_reset)
	  begin
	     r_s_state <= S_IDLE;
	     r_req <= 1'b0;
	     r_ack_s1 <= 1'b0;
	     r_ack_s2 <= 1'b0;
	  end
	else
	  begin
	     r_s_state <= n_s_state;
	     r_req <= n_req;
	     r_ack_s1 <= r_ack;
	     r_ack_s2 <= r_ack_s1;
	  end
	r_is_wr <= n_is_wr;
	r_addr <= n_addr;
	r_wdata <= n_wdata;
	r_wstrb <= n_wstrb;
	r_s_rdata <= n_s_rdata;
	r_s_resp <= n_s_resp;
     end // always_ff@ (posedge s_clk)

   // ---- henry side ----
   localparam M_IDLE = 2'd0;
   localparam M_ADDR = 2'd1;   // address (and write data) offered
   localparam M_RESP = 2'd2;   // waiting for B / R

   logic [1:0]    r_m_state, n_m_state;
   logic          r_aw_done, n_aw_done;
   logic          r_w_done, n_w_done;
   logic          n_ack;
   logic [31:0]   n_m_rdata;
   logic [1:0]    n_m_resp;
   (* ASYNC_REG = "TRUE" *) logic r_req_s1, r_req_s2;

   assign m_awaddr = r_addr;
   assign m_araddr = r_addr;
   assign m_wdata = r_wdata;
   assign m_wstrb = r_wstrb;
   assign m_awprot = 3'd0;
   assign m_arprot = 3'd0;
   assign m_awvalid = (r_m_state == M_ADDR) & r_is_wr & ~r_aw_done;
   assign m_wvalid = (r_m_state == M_ADDR) & r_is_wr & ~r_w_done;
   assign m_arvalid = (r_m_state == M_ADDR) & ~r_is_wr;
   assign m_bready = (r_m_state == M_RESP) & r_is_wr;
   assign m_rready = (r_m_state == M_RESP) & ~r_is_wr;

   always_comb
     begin
	n_m_state = r_m_state;
	n_aw_done = r_aw_done;
	n_w_done = r_w_done;
	n_ack = r_ack;
	n_m_rdata = r_m_rdata;
	n_m_resp = r_m_resp;
	case(r_m_state)
	  M_IDLE:
	    begin
	       if(r_req_s2 != r_ack)
		 begin
		    n_aw_done = 1'b0;
		    n_w_done = 1'b0;
		    n_m_state = M_ADDR;
		 end
	    end
	  M_ADDR:
	    begin
	       if(r_is_wr)
		 begin
		    if(m_awvalid & m_awready)
		      begin
			 n_aw_done = 1'b1;
		      end
		    if(m_wvalid & m_wready)
		      begin
			 n_w_done = 1'b1;
		      end
		    if(n_aw_done & n_w_done)
		      begin
			 n_m_state = M_RESP;
		      end
		 end
	       else if(m_arready)
		 begin
		    n_m_state = M_RESP;
		 end
	    end
	  M_RESP:
	    begin
	       if(r_is_wr & m_bvalid)
		 begin
		    n_m_rdata = 32'd0;
		    n_m_resp = m_bresp;
		    n_ack = ~r_ack;
		    n_m_state = M_IDLE;
		 end
	       else if(~r_is_wr & m_rvalid)
		 begin
		    n_m_rdata = m_rdata;
		    n_m_resp = m_rresp;
		    n_ack = ~r_ack;
		    n_m_state = M_IDLE;
		 end
	    end
	  default:
	    begin
	       n_m_state = M_IDLE;
	    end
	endcase // case (r_m_state)
     end // always_comb

   always_ff@(posedge m_clk)
     begin
	if(m_reset)
	  begin
	     r_m_state <= M_IDLE;
	     r_aw_done <= 1'b0;
	     r_w_done <= 1'b0;
	     r_ack <= 1'b0;
	     r_req_s1 <= 1'b0;
	     r_req_s2 <= 1'b0;
	  end
	else
	  begin
	     r_m_state <= n_m_state;
	     r_aw_done <= n_aw_done;
	     r_w_done <= n_w_done;
	     r_ack <= n_ack;
	     r_req_s1 <= r_req;
	     r_req_s2 <= r_req_s1;
	  end
	r_m_rdata <= n_m_rdata;
	r_m_resp <= n_m_resp;
     end // always_ff@ (posedge m_clk)

endmodule // f2_axil_cdc
