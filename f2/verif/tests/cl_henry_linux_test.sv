/* cl_henry_linux_test -- boot Linux on henry in the F2 shell testbench far enough
 * to see its first console lines.  The test does the host driver's job:
 *   1. load the DDR image from mkimg.py (kernel at its PA, ARCS firmware at the
 *      PROM with the kernel entry patched in) over PCIS, 4 KB at a time;
 *   2. boot from the PROM reset vector the way the driver does in sgi_mode;
 *   3. be the console: on each console interrupt (irq 0) drain the putchar FIFO
 *      over OCL.  The FIFO is 8 deep and the SCC waits while it is full, so this
 *      is what lets the guest make progress.
 * Stops at the end of the "Linux version" line, or after MAX_US of simulated time.
 * Build the CL with DISABLE_NEWPORT (no graphics: nobody answers GIO reads here). */
`include "common_base_test.svh"

module cl_henry_linux_test();
   import tb_type_defines_pkg::*;

   localparam string MANIFEST = "../../../boot/manifest.txt";   // from the sim run dir
   localparam int    MAX_WORDS = 8 * 1024 * 1024;               // largest region: 32 MB
   localparam int    MAX_US = 40000;

   bit [31:0]    r_img [0:MAX_WORDS-1];
   logic [63:0]  r_reg;
   logic [31:0]  r_q [$];
   int           r_errors;
   int           r_polls;
   string        r_text;
   string        r_line;
   bit           r_done;
   int           r_chars;
   /* the console and progress threads both use OCL; the BFM's peek hands back
    * whichever read data arrives first, so two threads reading at once can
    * swap results.  One OCL user at a time. */
   semaphore     r_ocl = new(1);

   /* drain the console FIFO; returns once it reads empty */
   task automatic drain_console();
      logic [63:0] ptrs, c;
      forever
	begin
	   r_ocl.get(1);
	   tb.peek_ocl(.addr(64'he8), .data(ptrs));          // reg 0x3a: {rptr[7:4], wptr[3:0]}
	   if(ptrs[3:0] == ptrs[7:4])
	     begin
		r_ocl.put(1);
		return;
	     end
	   tb.peek_ocl(.addr(64'hec), .data(c));             // reg 0x3b: the head character
	   tb.poke_ocl(.addr(64'he8), .data(32'h1));         // pop on the 0 -> 1 edge
	   tb.poke_ocl(.addr(64'he8), .data(32'h0));
	   r_ocl.put(1);
	   r_chars++;
	   if((c[7:0] == 8'h0a) || (c[7:0] == 8'h00))
	     begin
		$display("[%t] CONSOLE: %s", $realtime, r_line);
		if(r_line.len() >= 13)
		  begin
		     for(int i = 0; i + 13 <= r_line.len(); i++)
		       begin
			  if(r_line.substr(i, i + 12) == "Linux version")
			    begin
			       r_done = 1'b1;
			    end
		       end
		  end
		r_line = "";
	     end
	   else if(c[7:0] != 8'h0d)
	     begin
		r_line = {r_line, string'(c[7:0])};
	     end
	end
   endtask

   initial begin
      int fd, n;
      logic [63:0] ddr;
      int nwords;
      string hexf;
      longint t_start;

      r_errors = 0;
      r_done = 1'b0;
      r_line = "";
      r_chars = 0;
      tb.power_up(.clk_recipe_a(ClockRecipe::A0));
      tb.poke_stat(.addr(8'h0c), .intf("ddr"), .data(32'h0000_0000));
      tb.poke_stat(.addr(8'h0c), .intf("ddr"), .data(32'h0000_0001));
      tb.poke_stat(.addr(8'h0c), .intf("ddr"), .data(32'h0000_0000));
`ifndef AXI_MEMORY_MODEL
      tb.nsec_delay(27000);
`endif

      // ---- 1. load the image ----
      fd = $fopen(MANIFEST, "r");
      if(fd == 0)
	begin
	   $fatal(1, "cannot open %s (run mkimg.py via setup_cl.sh HENRY_KERNEL=)", MANIFEST);
	end
      while($fscanf(fd, "%h %h %s\n", ddr, nwords, hexf) == 3)
	begin
	   if(nwords > MAX_WORDS)
	     begin
		$fatal(1, "region %s: %0d words > MAX_WORDS", hexf, nwords);
	     end
	   $readmemh(hexf, r_img, 0, nwords - 1);
	   $display("[%t] loading %0d bytes at DDR %h", $realtime, nwords * 4, ddr);
	   for(int w = 0; w < nwords; w += 1024)
	     begin
		r_q.delete();
		for(int k = w; (k < w + 1024) && (k < nwords); k++)
		  begin
		     r_q.push_back(r_img[k]);
		  end
		tb.poke_pcis_wc(.addr(ddr + 64'(w) * 4), .data(r_q));
	     end
	end
      $fclose(fd);
      $display("[%t] image loaded", $realtime);

      // ---- 2. boot from the PROM, as the driver does in sgi_mode ----
      tb.poke_ocl(.addr(64'h18), .data(32'h0000_0000));   // reg 6: DDR base of guest PA 0
      tb.poke_ocl(.addr(64'h20), .data(32'h1fff_ffff));   // reg 8: address mask (512 MB)
      tb.poke_ocl(.addr(64'h00), .data(32'h0000_0000));   // reg 0: control
      tb.poke_ocl(.addr(64'h10), .data(32'h0000_0001));   // reg 4: core reset
      tb.poke_ocl(.addr(64'h10), .data(32'h0000_0000));
      tb.poke_ocl(.addr(64'h30), .data(32'h0000_0001));   // reg 0xc: sgi_mode
      tb.poke_ocl(.addr(64'h14), .data(32'hbfc0_0000));   // reg 5: resume PC = PROM reset vector
      r_polls = 0;
      do
	begin
	   #5us;
	   tb.peek_ocl(.addr(64'h28), .data(r_reg));        // reg 0xa: status, bit0 = ready
	   r_polls++;
	end
      while(!r_reg[0] && (r_polls < 160));
      if(!r_reg[0])
	begin
	   $fatal(1, "core never reported ready_for_resume");
	end
      $display("[%t] ready, running from the PROM", $realtime);
      tb.poke_ocl(.addr(64'h10), .data(32'h0000_000a));   // reg 4: run (8|2)
      t_start = $time;

      // ---- 3. console ----
      fork
	begin
	   while(!r_done)
	     begin
		/* wake on the console interrupt, or poll every 100 us regardless */
		fork
		   @(posedge tb.card.fpga.CL.cl_sh_apppf_irq_req[0]);
		   #100us;
		join_any
		disable fork;
		drain_console();
	     end
	end
	begin
	   forever
	     begin
		#1ms;
		r_ocl.get(1);
		tb.peek_ocl(.addr(64'h00), .data(r_reg));
		$write("[%t] progress: %0d insns", $realtime, r_reg[31:0]);
		tb.peek_ocl(.addr(64'h1c), .data(r_reg));
		r_ocl.put(1);
		$display(", last pc %08x, %0d console chars", r_reg[31:0], r_chars);
	     end
	end
	begin
	   #(MAX_US * 1us);
	end
      join_any
      disable fork;

      if(!r_done)
	begin
	   $error("no \"Linux version\" line within %0d us", MAX_US);
	   r_errors++;
	end
      else
	begin
	   $display("[%t] reached \"Linux version\" %0d us after the run command",
		    $realtime, ($time - t_start) / 1us);
	end

      tb.power_down();
      if(r_errors != 0)
	begin
	   $display("cl_henry_linux_test: %0d error(s)", r_errors);
	end
      /* the kit passes on its own error_count: fold in this test's errors too */
      report_pass_fail_status(r_errors == 0);
      $finish;
   end

endmodule // cl_henry_linux_test
