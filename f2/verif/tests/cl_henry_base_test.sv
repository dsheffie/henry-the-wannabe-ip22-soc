/* cl_henry_base_test -- bring-up of henry inside the F2 shell testbench.
 *   1. OCL: register 8 reads the "mips" magic -> the control-port crossing works.
 *   2. PCIS: load a tiny MIPS program into DDR, read it back.
 *   3. Boot it the way the host driver does (base, mask, reset pulse, resume PC,
 *      wait for ready, run) and check its uncached store landed in DDR -> henry's
 *      fetches and store crossed into the shell clock and reached DDR.
 *   4. Its console putchar raised exactly one host interrupt (irq 0) and the
 *      character reads back through the OCL console registers.
 * Memory is big-endian MIPS: the word at byte address a occupies bytes a..a+3,
 * most significant byte first, and byte i of a PCIS beat is data[8i+7:8i]. */
`include "common_base_test.svh"

module cl_henry_base_test();
   import tb_type_defines_pkg::*;

   /* with sgi_mode, IP22 RAM (PA 0x08000000..) sits at the same DDR offset */
   localparam [63:0] PROG_PA  = 64'h0800_1000;   // runs at kseg0 0x80001000 (PA 0x08001000)
   localparam [63:0] STORE_PA = 64'h0800_2000;   // the program stores here, uncached
   localparam [31:0] MAGIC    = 32'h1234_5678;

   logic [511:0] r_line, r_rd;
   logic [63:0]  r_reg;
   int           r_errors;
   int           r_polls;
   int           r_irqs [16];

   /* count the shell's acks, one per interrupt delivered */
   initial begin
      foreach(r_irqs[i])
	begin
	   r_irqs[i] = 0;
	end
      forever
	begin
	   @(posedge tb.card.fpga.CL.clk_main_a0);
	   for(int i = 0; i < 16; i++)
	     begin
		if(tb.card.fpga.CL.sh_cl_apppf_irq_ack[i] === 1'b1)
		  begin
		     r_irqs[i]++;
		  end
	     end
	end
   end

   /* put a big-endian 32-bit word at byte offset off of a 64-byte line */
   function automatic logic [511:0] put_be32(input logic [511:0] line,
					      input int off,
					      input logic [31:0] w);
      logic [511:0] t;
      t = line;
      t[8*off +: 8] = w[31:24];
      t[8*(off+1) +: 8] = w[23:16];
      t[8*(off+2) +: 8] = w[15:8];
      t[8*(off+3) +: 8] = w[7:0];
      return t;
   endfunction

   function automatic logic [31:0] get_be32(input logic [511:0] line,
					     input int off);
      return {line[8*off +: 8], line[8*(off+1) +: 8], line[8*(off+2) +: 8], line[8*(off+3) +: 8]};
   endfunction

   initial begin
      r_errors = 0;
      tb.power_up(.clk_recipe_a(ClockRecipe::A0));
      /* DDR init through the shell's stat bus, as AWS's DDR example does */
      tb.poke_stat(.addr(8'h0c), .intf("ddr"), .data(32'h0000_0000));
      tb.poke_stat(.addr(8'h0c), .intf("ddr"), .data(32'h0000_0001));
      tb.poke_stat(.addr(8'h0c), .intf("ddr"), .data(32'h0000_0000));
`ifndef AXI_MEMORY_MODEL
      tb.nsec_delay(27000);
`endif
      /* the henry MMCM locks and its reset synchronizer releases */
      #5us;

      // ---- 1. control port ----
      tb.peek_ocl(.addr(64'h20), .data(r_reg));
      $display("[%t] OCL reg 8 = %08x", $realtime, r_reg[31:0]);
      if(r_reg[31:0] != 32'h7370_696d)
	begin
	   $error("OCL reg 8: expected 7370696d (\"mips\"), got %08x", r_reg[31:0]);
	   r_errors++;
	end

      // ---- 2. program -> DDR ----
      r_line = '0;
      r_line = put_be32(r_line, 0,  32'h3c08_a800);   // lui  t0, 0xa800
      r_line = put_be32(r_line, 4,  32'h3508_2000);   // ori  t0, t0, 0x2000
      r_line = put_be32(r_line, 8,  32'h3c09_1234);   // lui  t1, 0x1234
      r_line = put_be32(r_line, 12, 32'h3529_5678);   // ori  t1, t1, 0x5678
      r_line = put_be32(r_line, 16, 32'h340a_0041);   // ori  t2, zero, 'A'
      r_line = put_be32(r_line, 20, 32'h408a_3800);   // mtc0 t2, $7       (console putchar)
      r_line = put_be32(r_line, 24, 32'had09_0000);   // sw   t1, 0(t0)    (uncached, PA 0x08002000)
      r_line = put_be32(r_line, 28, 32'h1000_ffff);   // b    .
      r_line = put_be32(r_line, 32, 32'h0000_0000);   // nop
      tb.poke_pcis(.addr(PROG_PA), .data(r_line), .strb({64{1'b1}}));
      tb.poke_pcis(.addr(STORE_PA), .data('0), .strb({64{1'b1}}));
      tb.peek_pcis(.addr(PROG_PA), .data(r_rd));
      if(r_rd != r_line)
	begin
	   $error("PCIS readback of the program line differs");
	   r_errors++;
	end

      // ---- 3. boot (the driver's sequence) ----
      tb.poke_ocl(.addr(64'h18), .data(32'h0000_0000));   // reg 6: DDR base of guest PA 0
      tb.poke_ocl(.addr(64'h20), .data(32'h1fff_ffff));   // reg 8: address mask (512 MB)
      tb.poke_ocl(.addr(64'h00), .data(32'h0000_0000));   // reg 0: control
      tb.poke_ocl(.addr(64'h10), .data(32'h0000_0001));   // reg 4: core reset
      tb.poke_ocl(.addr(64'h10), .data(32'h0000_0000));
      /* sgi_mode: henry is an IP22, so kseg0 0x80001000 is PA 0x08001000 (low
       * RAM alias); the fold puts IP22 RAM at the same DDR offset and the
       * PROM window (PA 0x1fxxxxxx) at DDR 0x10xxxxxx */
      tb.poke_ocl(.addr(64'h30), .data(32'h0000_0001));   // reg 0xc: sgi_mode
      tb.poke_ocl(.addr(64'h14), .data(32'h8000_1000));   // reg 5: resume PC
      /* after reset the L1I clears its 16K-entry predictor table one entry per
       * cycle, then the L1s and L2 flush: a few hundred us at 100 MHz */
      r_polls = 0;
      do
	begin
	   #5us;
	   tb.peek_ocl(.addr(64'h28), .data(r_reg));        // reg 0xa: status, bit0 = ready
	   r_polls++;
	end
      while(!r_reg[0] && (r_polls < 160));
      $display("[%t] ready after %0d polls (status %08x)", $realtime, r_polls, r_reg[31:0]);
      if(!r_reg[0])
	begin
	   $error("core never reported ready_for_resume");
	   r_errors++;
	end
      tb.poke_ocl(.addr(64'h10), .data(32'h0000_000a));   // reg 4: run (8|2)

      r_polls = 0;
      do
	begin
	   #2us;
	   tb.peek_pcis(.addr(STORE_PA), .data(r_rd));
	   r_polls++;
	end
      while((get_be32(r_rd, 0) != MAGIC) && (r_polls < 50));
      $display("[%t] word at DDR 0x08002000 = %08x after %0d polls", $realtime, get_be32(r_rd, 0), r_polls);
      if(get_be32(r_rd, 0) != MAGIC)
	begin
	   $error("the program's store never reached DDR");
	   r_errors++;
	end

      tb.peek_ocl(.addr(64'h1c), .data(r_reg));
      $display("[%t] OCL reg 7 (last PC) = %08x", $realtime, r_reg[31:0]);

      // ---- 4. console: the 'A' woke the host on irq 0 and reads back over OCL ----
      tb.peek_ocl(.addr(64'he8), .data(r_reg));            // reg 0x3a: {rptr[7:4], wptr[3:0]}
      $display("[%t] console fifo ptrs %02x, irq counts 0..5: %0d %0d %0d %0d %0d %0d", $realtime,
	       r_reg[7:0], r_irqs[0], r_irqs[1], r_irqs[2], r_irqs[3], r_irqs[4], r_irqs[5]);
      if(r_reg[3:0] == r_reg[7:4])
	begin
	   $error("console FIFO is empty: the putchar never arrived");
	   r_errors++;
	end
      tb.peek_ocl(.addr(64'hec), .data(r_reg));            // reg 0x3b: the head character
      if(r_reg[7:0] != 8'h41)
	begin
	   $error("console: expected 'A' (41), got %02x", r_reg[7:0]);
	   r_errors++;
	end
      if(r_irqs[0] != 1)
	begin
	   $error("console: expected exactly 1 interrupt on irq 0, got %0d", r_irqs[0]);
	   r_errors++;
	end
      for(int i = 1; i < 16; i++)
	begin
	   if(r_irqs[i] != 0)
	     begin
		$error("unexpected interrupt(s) on irq %0d: %0d", i, r_irqs[i]);
		r_errors++;
	     end
	end

      tb.power_down();
      if(r_errors != 0)
	begin
	   $display("cl_henry_base_test: %0d error(s)", r_errors);
	end
      /* the kit passes on its own error_count: fold in this test's errors too */
      report_pass_fail_status(r_errors == 0);
      $finish;
   end

endmodule // cl_henry_base_test
