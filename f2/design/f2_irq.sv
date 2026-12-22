/* Host interrupts for the work the host driver used to poll for.
 *
 * Every source already carries its own request/acknowledge protocol (a counter
 * henry advances and the host echoes or consumes), so an interrupt is only a
 * wakeup: "go and look".  It holds no state the host has to clear.  Each
 * counter moves only once its staging-ring write has completed in DRAM, so the
 * host never wakes before the data it is woken for is visible.
 *
 *   irq 0  console output  putchar FIFO write pointer moved
 *   irq 1  SCSI request    scsi_req_seq moved
 *   irq 2  SCSI completion scsi_cq_prod moved
 *   irq 3  ENET TX         tx_prod moved
 *   irq 4  GIO record      gio_prod moved
 *   irq 5  core stopped    break / reserved instruction / bad address rose
 *
 * f2_irq_events (henry clock): one toggle bit per source, flipped on each event.
 * f2_irq_req (shell clock): synchronizes the toggles; an edge marks the source
 * pending; a pending source pulses cl_sh_apppf_irq_req[x] unless one is already
 * outstanding on x (the shell's rule), and events that arrive meanwhile
 * coalesce into one more interrupt after sh_cl_apppf_irq_ack[x]. */

module f2_irq_events
  (input  logic        clk,
   input  logic        reset,
   input  logic [3:0]  con_wptr,
   input  logic [31:0] scsi_req_seq,
   input  logic [31:0] scsi_cq_prod,
   input  logic [31:0] enet_tx_prod,
   input  logic [31:0] gio_prod,
   input  logic        stopped,
   output logic [5:0]  tog);

   logic [3:0]  r_con;
   logic [31:0] r_req, r_cq, r_tx, r_gio;
   logic        r_stopped;
   logic [5:0]  r_tog, n_tog;

   always_comb
     begin
	n_tog = r_tog ^ {stopped & ~r_stopped,
			 gio_prod != r_gio,
			 enet_tx_prod != r_tx,
			 scsi_cq_prod != r_cq,
			 scsi_req_seq != r_req,
			 con_wptr != r_con};
     end

   always_ff@(posedge clk)
     begin
	r_con <= con_wptr;
	r_req <= scsi_req_seq;
	r_cq <= scsi_cq_prod;
	r_tx <= enet_tx_prod;
	r_gio <= gio_prod;
	r_stopped <= stopped;
	r_tog <= reset ? 6'd0 : n_tog;
     end

   assign tog = r_tog;

endmodule // f2_irq_events

module f2_irq_req #(parameter int N = 6)
  (input  logic         clk,
   input  logic         reset,
   input  logic [N-1:0] tog,       // from f2_irq_events, another clock
   output logic [15:0]  irq_req,
   input  logic [15:0]  irq_ack);

   (* ASYNC_REG = "TRUE" *) logic [N-1:0] r_s1, r_s2;
   logic [N-1:0] r_s3;
   logic [N-1:0] r_pend, n_pend, r_out, n_out, r_req, n_req;
   logic [N-1:0] t_fire;

   always_comb
     begin
	t_fire = r_pend & ~r_out;
	n_req = t_fire;
	n_pend = (r_pend & ~t_fire) | (r_s2 ^ r_s3);
	n_out = (r_out | t_fire) & ~irq_ack[N-1:0];
     end

   always_ff@(posedge clk)
     begin
	r_s1 <= tog;
	r_s2 <= r_s1;
	r_s3 <= r_s2;
	r_pend <= reset ? '0 : n_pend;
	r_out <= reset ? '0 : n_out;
	r_req <= reset ? '0 : n_req;
     end

   assign irq_req = {{(16-N){1'b0}}, r_req};

endmodule // f2_irq_req
