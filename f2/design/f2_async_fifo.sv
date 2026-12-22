/* f2_async_fifo -- a 16-entry first-word-fall-through async FIFO (xpm_fifo_async).
 * wr_reset is synchronous to wr_clk; xpm carries it to the read side.  While
 * the FIFO is coming out of reset it reports full (write side) and empty (read
 * side), so callers only need full/empty. */
module f2_async_fifo #(parameter W = 32)
  (input  logic          wr_clk,
   input  logic          wr_reset,
   input  logic          wr_en,
   input  logic [W-1:0]  din,
   output logic          full,
   input  logic          rd_clk,
   input  logic          rd_en,
   output logic [W-1:0]  dout,
   output logic          empty);

   wire w_full, w_empty, w_wr_rst_busy, w_rd_rst_busy;

   assign full = w_full | w_wr_rst_busy;
   assign empty = w_empty | w_rd_rst_busy;

   xpm_fifo_async #(.FIFO_MEMORY_TYPE("distributed"),
		    .FIFO_WRITE_DEPTH(16),
		    .WRITE_DATA_WIDTH(W),
		    .READ_DATA_WIDTH(W),
		    .READ_MODE("fwft"),
		    .FIFO_READ_LATENCY(0),
		    .USE_ADV_FEATURES("0000"),
		    .CDC_SYNC_STAGES(2),
		    .RELATED_CLOCKS(0))
   u_fifo
     (.sleep(1'b0),
      .rst(wr_reset),
      .wr_clk(wr_clk),
      .wr_en(wr_en & ~full),
      .din(din),
      .full(w_full),
      .prog_full(),
      .wr_data_count(),
      .overflow(),
      .wr_rst_busy(w_wr_rst_busy),
      .almost_full(),
      .wr_ack(),
      .rd_clk(rd_clk),
      .rd_en(rd_en & ~empty),
      .dout(dout),
      .empty(w_empty),
      .prog_empty(),
      .rd_data_count(),
      .underflow(),
      .rd_rst_busy(w_rd_rst_busy),
      .almost_empty(),
      .data_valid(),
      .injectsbiterr(1'b0),
      .injectdbiterr(1'b0),
      .sbiterr(),
      .dbiterr());

endmodule // f2_async_fifo
