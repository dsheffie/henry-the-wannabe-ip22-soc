// -----------------------------------------------------------------------------
// ioc.sv -- SGI Indy IOC2 I/O controller @ phys 0x1fbd9800 .. 0x1fbd98ff
// (a sub-window of the HPC3 space).  Models the two boot-critical pieces:
//   * SYSID  @ +0x58 : guinness/Indy board id; getsysid masks bits[7:0] for 0x20.
//   * Z8530 SCC @ +0x30 (16 B, "ab_dc"): byte b is DATA iff (b>>2)&1, else CONTROL.
//     CONTROL reads -> RR0 (Tx-empty|all-sent = 0x44) so IRIX's du driver always
//     thinks it can transmit; DATA writes are the serial console TX (scc_tx_*).
// (from r9999 sgi_hpc.cc + sgi_scc.cc).  Line base `offs` is 16-byte aligned.
// -----------------------------------------------------------------------------

module ioc
  #(parameter int CLK_MHZ = 100)   // core clock; the PIT divides it down to exactly 1 MHz
   (input  logic         clk,
    input  logic         reset,
    input  logic         sel,
    input  logic         is_store,
    input  logic [7:0]   offs,       // line base, byte offset within IOC2 (addr & 0xff)
    input  logic [15:0]  mask,
    input  logic [127:0] wdata,
    input  logic         con_full,   // SoC console FIFO full -> SCC Tx not ready (backpressure)
    output logic [127:0] rdata,
    output logic         scc_tx_valid,
    output logic [7:0]   scc_tx_byte,
    output logic         timer0_irq,   // 8254 counter0 -> INT3 Timer0 (CPU IP4)
    output logic         timer1_irq,   // 8254 counter1 -> INT3 Timer1 (CPU IP5); IP28 only, else 0
    input  logic         scc_rx_push,  // host/TB: push one byte into the SCC chanA Rx FIFO
    input  logic [7:0]   scc_rx_data,
    output logic         rx_avail,     // SCC Rx FIFO non-empty -> INT3 map_src[5] (Serial DUART)
    output logic         rx_full,      // SCC Rx FIFO full -> producer (ARM/PS) must not push (flow-control)
    output logic         scc_tx_int);  // SCC Tx-buffer-empty IRQ -> map_src[5] (joins rx_avail)

   // SYSID stored 0x26000000 -> BE lw yields 0x00000026 (board id in bits[7:0]).
   // IP28: 0x1b = Full House (bit 0), board rev 13 (r9999 sgi_hpc.cc, IRIS)
`ifdef ENABLE_IP28
   localparam [31:0] IOC2_SYSID = 32'h1b000000;
`else
   localparam [31:0] IOC2_SYSID = 32'h26000000;
`endif
   localparam [7:0]  SCC_RR0    = 8'h44;       // RR0: Tx-Buffer-Empty | All-Sent
   // Tx-Buffer-Empty (bit2) reflects "console FIFO can accept a byte": clear it
   // when the FIFO is full so the du driver's RR0 poll rate-limits to the drain
   // (otherwise it blasts and overflows the 8-deep FIFO -> dropped console bytes).
   // RR0 also carries bit0 = Rx Char Available (set while the chanA Rx FIFO is non-empty).
   // (Per-channel RR0 incl. the Tx busy term is built below: w_rr0_a / w_rr0_b.)

   wire w_scc = (offs == 8'h30);               // the SCC 16-byte window @ IOC+0x30

   // ---- i8254 PIT counter 2 (IP22 timer calibration; ip22-time.c dosample) ----
   // tcword = IOC byte 0xbf (line 0xb0, byte 15); tcnt2 = IOC byte 0xbb (byte 11).
   // NO interrupt: the kernel drives the tick from CP0 Count/Compare (the real 8254
   // IRQ is buggy on IP22), so the 8254 is calibration-only -- dosample programs
   // cnt2, then polls the latched value until its high byte reads 0, measuring CP0
   // Count over the interval. We tie the down-count to a free-running cycle counter
   // so the poll converges with a sane, deterministic CP0-Count delta.
   // The IP22 i8254 is clocked at EXACTLY 1 MHz -- NOT the PC's 1.193182 MHz
   // (kernel asm/sgi/ioc.h: "Unlike in PCs it's clocked at exactly 1MHz",
   // SGINT_TIMER_CLOCK = 1000000). Both IRIX and Linux dosample calibration assume
   // 1 MHz (mips_hpt_frequency = CP0-Count-delta / (PIT-count / 1 MHz)). So clock
   // the down-count at 1 MHz: divide the core clock by CLK_MHZ. A wrong rate
   // (the old /8 = 12.5 MHz) corrupts the calibration -> Linux timekeeping_advance
   // runs away on a bogus frequency; /84 (1.193 MHz) booted but skewed timing ~19%.
`ifdef ENABLE_IP28
   // IP28: IRIX ticks on 8254 counters 0/1, so the PIT must run at its real rate
   // against the CPU in sim too -- the /2 shortcut below made every tick 50x too
   // frequent and the kernel spent its time in the clock interrupt
   localparam int PIT_DIV = CLK_MHZ;
`elsif VERILATOR
   // SIM ONLY: a tiny divider shrinks the CPU-clock calibration (_cpuclkper100ticks)
   // so IRIX's us_delay busy-waits collapse -- otherwise RTL sim is far too slow to
   // run through them (the interp_mips FASTDELAY=1 analog). Synth keeps the real
   // 1 MHz PIT (timekeeping accuracy). Booting/console/SCSI don't need precise us.
   localparam int PIT_DIV = 2;
`else
   localparam int PIT_DIV = CLK_MHZ;           // core-clock / PIT-rate (1 MHz)
`endif
   wire        w_pit          = (offs == 8'hb0);
   wire        w_pit_tcword_wr= sel &  is_store & w_pit & mask[15];
   wire        w_pit_tcnt2_wr = sel &  is_store & w_pit & mask[11];
   wire        w_pit_tcnt2_rd = sel & ~is_store & w_pit & mask[11];
   wire [7:0]  w_pit_tcword   = wdata[127:120];   // tcword = byte 15
   wire [7:0]  w_pit_tcnt2_in = wdata[95:88];     // tcnt2  = byte 11

   logic [31:0] r_cycle;        // PIT-tick counter, advanced at ~1.193 MHz by r_presc
   localparam int PRESC_W = $clog2(PIT_DIV);
   logic [PRESC_W-1:0] r_presc; // core-clock prescaler, 0..PIT_DIV-1 (no RTL divider)
   logic [15:0] r_t2_load, r_t2_latch;
   logic [31:0] r_t2_at;                        // cycle snapshot at (re)load
   logic        r_t2_wr_phase, r_t2_rd_phase, r_t2_loading;

   wire [31:0] w_t2_dec    = (r_cycle - r_t2_at);   // r_cycle is already at the PIT rate
   wire [15:0] w_t2_val    = (w_t2_dec >= {16'd0, r_t2_load}) ? 16'd0
                                                              : (r_t2_load - w_t2_dec[15:0]);
   wire [7:0]  w_t2_rdbyte = r_t2_rd_phase ? r_t2_latch[15:8] : r_t2_latch[7:0];

   // ---- SCC channel-A Rx FIFO (serial console input -> INT3 serial mappable) ----
   // Host bytes are pushed via scc_rx_push/scc_rx_data. RR0 bit0 (Rx Char Available,
   // above) reflects FIFO non-empty; a read of the chanA DATA byte (line 0x30 byte 7,
   // mask[7] = IOC 0x37) returns the front byte and pops it. rx_avail drives INT3
   // map_src[5] (Serial DUART) -- the SCC is an internal IOC2 macrocell, so this
   // mappable source lives here, not on an external pin. Level-triggered: rx_avail
   // stays high until the FIFO drains, so the ISR clears the IRQ by reading the bytes.
   localparam int RXN = 8;
   logic [7:0] r_rx_fifo [0:RXN-1];
   logic [2:0] r_rx_wptr, r_rx_rptr;
   logic [3:0] r_rx_count;
   wire        w_rx_empty = (r_rx_count == 4'd0);
   wire        w_rx_full  = (r_rx_count == 4'(RXN));
   wire [7:0]  w_rx_front = r_rx_fifo[r_rx_rptr];
   wire        w_rx_rd    = sel & ~is_store & w_scc & mask[7];   // chanA DATA read @0x37
   wire        w_rx_push  = scc_rx_push & ~w_rx_full;
   wire        w_rx_pop   = w_rx_rd     & ~w_rx_empty;
   assign      rx_avail   = ~w_rx_empty;
   assign      rx_full    = w_rx_full;    // flow-control status for the ARM/PS producer

   always_ff @(posedge clk) begin
      if(reset) begin
         r_rx_wptr  <= 3'd0;
         r_rx_rptr  <= 3'd0;
         r_rx_count <= 4'd0;
      end
      else begin
         if(w_rx_push) begin
            r_rx_fifo[r_rx_wptr] <= scc_rx_data;
            r_rx_wptr            <= r_rx_wptr + 3'd1;
         end
         if(w_rx_pop)
            r_rx_rptr <= r_rx_rptr + 3'd1;
         case({w_rx_push, w_rx_pop})
           2'b10:   r_rx_count <= r_rx_count + 4'd1;
           2'b01:   r_rx_count <= r_rx_count - 4'd1;
           default: r_rx_count <= r_rx_count;
         endcase
      end
   end

   // ---- Z8530 SCC Tx interrupt (ported from validated interp_mips sgi_scc.cc) ----
   // Tx-IP is set on transmit COMPLETION (a written char finishes shifting out),
   // NOT on the data write; the next data write CLEARS it (re-arm -> deasserts the
   // serial IRQ so the kernel can return to userspace), as does WR0=RES_Tx_P. The
   // pending Tx int is gated live on WR1.TxINT_ENAB. Cross-validated vs MAME /
   // Linux ip22zilog / NetBSD zstty / IRIS. Per channel (0=B,1=A); the chip-wide
   // RR3 (read at register pointer 3) exposes both channels' Tx-IP. scc_tx_int
   // joins rx_avail on map_src[5] (Serial DUART) -> LIO2 -> CPU IP2.
   localparam [7:0]  SCC_CMD_MASK    = 8'h38;   // WR0 command field [5:3]
   localparam [7:0]  SCC_CMD_PNT_HI  = 8'h08;   // point-high: +8 to the register pointer
   localparam [7:0]  SCC_CMD_RES_TXP = 8'h28;   // reset Tx int pending
   localparam [7:0]  SCC_CHBTxIP     = 8'h02;   // RR3 channel-B Tx-IP
   localparam [7:0]  SCC_CHATxIP     = 8'h10;   // RR3 channel-A Tx-IP
   localparam [7:0]  SCC_CHBRxIP     = 8'h04;   // RR3 channel-B Rx-IP (IRIX console = chanB)
   localparam [7:0]  SCC_CHARxIP     = 8'h20;   // RR3 channel-A Rx-IP
   localparam [15:0] TX_DRAIN        = 16'd512; // cycles a char shifts out before completion

   logic [3:0]  r_scc_ptr   [0:1];  // RR/WR register pointer per channel (0..15)
   logic [7:0]  r_scc_wr1   [0:1];  // WR1 per channel (TxINT_ENAB = bit1)
   logic        r_scc_tx_ip [0:1];  // Tx-buffer-empty int pending (set on completion)
   logic        r_scc_busy  [0:1];  // a char is shifting out (buffer not empty)
   logic [15:0] r_scc_cnt   [0:1];  // shift-out countdown to completion

   // classify the (single) masked SCC byte access: data iff (b>>2)&1, channel = (b>>3)&1.
   logic        w_scc_ctrl, w_scc_data, w_scc_ch;
   logic [7:0]  w_scc_wbyte;
   always_comb begin
      w_scc_ctrl  = 1'b0;
      w_scc_data  = 1'b0;
      w_scc_ch    = 1'b0;
      w_scc_wbyte = 8'h0;
      if(sel & w_scc)
        for(integer b = 0; b < 16; b = b + 1)
          if(mask[b]) begin
             w_scc_ch    = (b >> 3) & 1;
             w_scc_wbyte = wdata[8*b +: 8];   // capture the byte for BOTH ctrl and data
             if(((b >> 2) & 1) == 1) w_scc_data = 1'b1;   // WR/RR data reg
             else                    w_scc_ctrl = 1'b1;   // WR0 cmd / WR1 / pointer (carries the byte)
          end
   end

   // gated per-channel Tx interrupt; chip-wide RR3 exposes both channels' Tx-IP.
   wire       w_tx_int0 = r_scc_wr1[0][1] & r_scc_tx_ip[0];
   wire       w_tx_int1 = r_scc_wr1[1][1] & r_scc_tx_ip[1];
   // gated per-channel Rx interrupt: WR1 Rx-int mode (bits 4:3) enabled & a char
   // waiting. IRIX's console getty reads RR3 to find the pending source and will
   // NOT read the char unless its Rx-IP bit is set here (validated via interp_mips:
   // without this, the getty takes the IP2, sees no Rx-IP in RR3, and never reads).
   wire       w_rx_int0 = (r_scc_wr1[0][4:3] != 2'b00) & rx_avail;  // chanB (console)
   wire       w_rx_int1 = (r_scc_wr1[1][4:3] != 2'b00) & rx_avail;  // chanA
   wire [7:0] w_rr3     = (w_tx_int1 ? SCC_CHATxIP : 8'h0) | (w_tx_int0 ? SCC_CHBTxIP : 8'h0)
                        | (w_rx_int1 ? SCC_CHARxIP : 8'h0) | (w_rx_int0 ? SCC_CHBRxIP : 8'h0);
   assign     scc_tx_int = w_tx_int0 | w_tx_int1;

   // RR0 per channel: Tx-Buffer-Empty (bit2) clear while shifting or while the
   // console FIFO is full (backpressure rate-limits the poll); bit0 = Rx avail.
   wire [7:0] w_rr0_b = ((con_full | r_scc_busy[0]) ? (SCC_RR0 & 8'hfb) : SCC_RR0) | (rx_avail ? 8'h01 : 8'h00);
   wire [7:0] w_rr0_a = ((con_full | r_scc_busy[1]) ? (SCC_RR0 & 8'hfb) : SCC_RR0) | (rx_avail ? 8'h01 : 8'h00);

   // RR1 (Rx error/status) per channel: report a CLEAN receive -- D4 parity / D5
   // overrun / D6 framing all clear (else IRIX's du ISR reads RR1, sees a bogus
   // framing error, and DROPS the console char -> post-login hang). D0 = All Sent
   // reflects Tx idle. (Mirrors the interp_mips sgi_scc.cc RR1 fix.)
   wire [7:0] w_rr1_b = r_scc_busy[0] ? 8'h00 : 8'h01;
   wire [7:0] w_rr1_a = r_scc_busy[1] ? 8'h00 : 8'h01;

   always_ff @(posedge clk) begin
      if(reset) begin
         for(integer i = 0; i < 2; i = i + 1) begin
            r_scc_ptr[i]   <= 4'd0;
            r_scc_wr1[i]   <= 8'd0;
            r_scc_tx_ip[i] <= 1'b0;
            r_scc_busy[i]  <= 1'b0;
            r_scc_cnt[i]   <= 16'd0;
         end
      end
      else begin
         // shift-out timing: a busy char completes -> raise the Tx-IP edge.
         for(integer i = 0; i < 2; i = i + 1)
           if(r_scc_busy[i]) begin
              if(r_scc_cnt[i] == 16'd0) begin r_scc_busy[i] <= 1'b0; r_scc_tx_ip[i] <= 1'b1; end
              else                           r_scc_cnt[i]  <= r_scc_cnt[i] - 16'd1;
           end
         // SCC register access (placed last so a data-write re-arm wins over a
         // same-cycle completion on the same channel).
         if(w_scc_ctrl & is_store) begin
            if(r_scc_ptr[w_scc_ch] == 4'd0) begin   // WR0: command + next register pointer
               if((w_scc_wbyte & SCC_CMD_MASK) == SCC_CMD_RES_TXP) r_scc_tx_ip[w_scc_ch] <= 1'b0;
               r_scc_ptr[w_scc_ch] <= {((w_scc_wbyte & SCC_CMD_MASK) == SCC_CMD_PNT_HI), w_scc_wbyte[2:0]};
            end
            else begin                              // write WR[ptr]; pointer auto-resets
               if(r_scc_ptr[w_scc_ch] == 4'd1) r_scc_wr1[w_scc_ch] <= w_scc_wbyte;
               r_scc_ptr[w_scc_ch] <= 4'd0;
            end
         end
         else if(w_scc_ctrl & ~is_store)            // control read: pointer auto-resets to 0
           r_scc_ptr[w_scc_ch] <= 4'd0;
         else if(w_scc_data & is_store & ~con_full) begin  // data write accepted: re-arm + shift
            r_scc_tx_ip[w_scc_ch] <= 1'b0;
            r_scc_busy[w_scc_ch]  <= 1'b1;
            r_scc_cnt[w_scc_ch]   <= TX_DRAIN;
         end
      end
   end

   always_comb begin
      rdata = '0;
      if(w_scc) begin
         // SCC CONTROL read -> RR[pointer] (RR0, or RR3 chip-wide IP); DATA read
         // (byte 7) -> Rx FIFO front.
         for(integer b = 0; b < 16; b = b + 1)
           if(mask[b] & (((b>>2)&1) == 0))
             rdata[8*b +: 8] = (r_scc_ptr[(b>>3)&1] == 4'd3) ? w_rr3
                             : (r_scc_ptr[(b>>3)&1] == 4'd0) ? (((b>>3)&1) ? w_rr0_a : w_rr0_b)
                             : (r_scc_ptr[(b>>3)&1] == 4'd1) ? (((b>>3)&1) ? w_rr1_a : w_rr1_b)
                             : 8'h0;
         if(mask[7])
           rdata[63:56] = w_rx_front;   // chanA DATA = byte 7
      end
      else if(w_pit) begin
         // i8254 counter 2 read: tcnt2 (byte 11) returns the latched lo/hi byte.
         if(mask[11])
           rdata[95:88] = w_t2_rdbyte;   // tcnt2 = byte 11
      end
      else begin
         // word-granular IOC2 regs (only SYSID @ +0x58 modeled)
         for(integer i = 0; i < 4; i = i + 1)
           if(mask[4*i +: 4] == 4'hf && ((offs + 8'(4*i)) == 8'h58))
             rdata[32*i +: 32] = IOC2_SYSID;
`ifdef ENABLE_IP28
         // ... and as a byte at +0x5b (Linux reads sgioc->sysid; the word's low byte)
         if(mask[11] && (offs == 8'h50))
           rdata[95:88] = IOC2_SYSID[31:24];
`endif
      end
   end

   // SCC DATA write -> serial console TX byte (combinational, on the accept cycle).
   // A control-port write with the pointer at WR8 (the Tx buffer) is a transmit too:
   // the SGI PROM's early putc writes WR0 = point-high, then the char.
   always_comb begin
      scc_tx_valid = 1'b0;
      scc_tx_byte  = 8'h0;
      if(sel & is_store & w_scc)
        for(integer b = 0; b < 16; b = b + 1)
          if(mask[b] & ((((b>>2)&1) == 1) | (r_scc_ptr[(b>>3)&1] == 4'd8))) begin
             scc_tx_valid = 1'b1;
             scc_tx_byte  = wdata[8*b +: 8];
          end
   end

   // i8254 PIT state: free-running cycle counter + the latch/2-byte-load/lo-hi-read
   // protocol. sel is a one-cycle accept pulse, so each access updates state once.
   always_ff @(posedge clk) begin
      if(reset) begin
         r_cycle       <= 32'd0;
         r_presc       <= '0;
         r_t2_load     <= 16'd0;
         r_t2_latch    <= 16'd0;
         r_t2_at       <= 32'd0;
         r_t2_wr_phase <= 1'b0;
         r_t2_rd_phase <= 1'b0;
         r_t2_loading  <= 1'b0;
      end
      else begin
         // prescaler: advance the PIT tick once per PIT_DIV core clocks (~1.193 MHz),
         // no RTL divider -- just a counter + compare.
         if(r_presc == (PIT_DIV - 1)) begin
            r_presc <= '0;
            r_cycle <= r_cycle + 32'd1;
         end
         else
            r_presc <= r_presc + 1'b1;
         // tcword write: RW field (bits[5:4]) == 0 is a counter-latch command;
         // otherwise it programs (or stops) cnt2 -> expect a 2-byte counter load.
         if(w_pit_tcword_wr) begin
            if(w_pit_tcword[5:4] == 2'b00) begin
               r_t2_latch    <= w_t2_val;
               r_t2_rd_phase <= 1'b0;
            end
            else begin
               r_t2_loading  <= 1'b1;
               r_t2_wr_phase <= 1'b0;
            end
         end
         // tcnt2 write: low byte then high byte; on the high byte the counter
         // (re)loads and the down-count restarts from the current cycle.
         if(w_pit_tcnt2_wr & r_t2_loading) begin
            if(r_t2_wr_phase == 1'b0) begin
               r_t2_load[7:0] <= w_pit_tcnt2_in;
               r_t2_wr_phase  <= 1'b1;
            end
            else begin
               r_t2_load[15:8] <= w_pit_tcnt2_in;
               r_t2_wr_phase   <= 1'b0;
               r_t2_loading    <= 1'b0;
               r_t2_at         <= r_cycle;
            end
         end
         // tcnt2 read: return latched lo byte then hi byte (toggle each read).
         if(w_pit_tcnt2_rd)
           r_t2_rd_phase <= ~r_t2_rd_phase;
      end
   end

   // ---- i8254 counter 0 -> Timer0 interrupt (INT3 Level2 / CPU IP4) ----
   // Periodic down-counter at the PIT rate (shares r_presc with counter2).
   // Models the Intel 82C54 in Mode 2 (Rate Generator) / Mode 3 (Square Wave):
   // a divide-by-N counter that, at terminal count, emits the interrupt edge and
   // reloads, repeating every N PIT ticks. (Intel 82C54 datasheet, order #23124406:
   // Mode 2 is "typically used to generate a Real Time Clock interrupt.") We model
   // only the interrupt EDGE -- a 1-cycle timer0_irq pulse -- not the OUT duty
   // cycle, and ignore the mode bits (always periodic reload).
   // Programming: the control word (tcword) selects the counter via bits[7:6]
   // (00 = counter0) and the access mode via bits[5:4] (11 = LSB-then-MSB); then
   // the 2-byte count is written LSB then MSB. tcnt0 = IOC byte 0xb3: the 82C54 is
   // an 8-bit part on the low byte lane, so it sits at slot 0xb0 + 3 (mask[3]).
   // NB IP22 Linux/IRIX drive the system tick from CP0 Count/Compare (IP7), not
   // this 8254 IRQ; the 8254 is calibration-only there. Kept as the cleanest
   // testable real INT3 source (tests/pit).
   wire        w_pit_tcnt0_wr = sel & is_store & w_pit & mask[3];
   wire [7:0]  w_pit_tcnt0_in = wdata[31:24];   // tcnt0 = byte 3

   logic [15:0] r_t0_load, r_t0_count;
   logic        r_t0_wr_phase, r_t0_loading, r_t0_running;
   logic        r_timer0_irq;
   wire         w_pit_tick = (r_presc == (PIT_DIV - 1));
`ifdef ENABLE_IP28
   /* IP28: counters 0 (rtclock -> IP4) and 1 (kgclock -> IP5) count counter 2's output,
    * not the PIT clock -- startrtclock loads counter 2 with 200 and counter 0 with 50 ->
    * 1 MHz / 200 / 50 = 100 Hz, and IRIX IP28 ticks only on these.  Counter 2 as a rate
    * generator: one output pulse every r_t2_load PIT ticks after its load (the one-shot
    * r_t2_at readback above is untouched).  Reference: r9999 sgi_hpc.cc pit_period. */
   logic [15:0] r_t2_div;
   logic        r_t2_out;
   always_ff @(posedge clk)
     begin
        if(reset)
          begin
             r_t2_div <= 16'd0;
             r_t2_out <= 1'b0;
          end
        else
          begin
             r_t2_out <= 1'b0;
             if(w_pit_tcnt2_wr & r_t2_loading & r_t2_wr_phase)
               begin
                  r_t2_div <= {w_pit_tcnt2_in, r_t2_load[7:0]};
               end
             else if(w_pit_tick)
               begin
                  if(r_t2_div <= 16'd1)
                    begin
                       r_t2_out <= 1'b1;
                       r_t2_div <= r_t2_load;
                    end
                  else
                    begin
                       r_t2_div <= r_t2_div - 16'd1;
                    end
               end
          end
     end // always_ff
   wire         w_t01_clk = r_t2_out;
`else
   wire         w_t01_clk = w_pit_tick;
`endif

   always_ff @(posedge clk) begin
      if(reset) begin
         r_t0_load     <= 16'd0;
         r_t0_count    <= 16'd0;
         r_t0_wr_phase <= 1'b0;
         r_t0_loading  <= 1'b0;
         r_t0_running  <= 1'b0;
         r_timer0_irq  <= 1'b0;
      end
      else begin
         r_timer0_irq <= 1'b0;                       // 1-cycle terminal-count pulse
         // tcword selecting counter0 (SC1:SC0 = 00) arms a 2-byte counter load.
         if(w_pit_tcword_wr & (w_pit_tcword[7:6] == 2'b00)) begin
            r_t0_loading  <= 1'b1;
            r_t0_wr_phase <= 1'b0;
            r_t0_running  <= 1'b0;
         end
         // tcnt0 write: low byte then high byte; on the high byte (re)load + run.
         if(w_pit_tcnt0_wr & r_t0_loading) begin
            if(r_t0_wr_phase == 1'b0) begin
               r_t0_load[7:0] <= w_pit_tcnt0_in;
               r_t0_wr_phase  <= 1'b1;
            end
            else begin
               r_t0_load[15:8] <= w_pit_tcnt0_in;
               r_t0_count      <= {w_pit_tcnt0_in, r_t0_load[7:0]};
               r_t0_wr_phase   <= 1'b0;
               r_t0_loading    <= 1'b0;
               r_t0_running    <= 1'b1;
            end
         end
         // down-count once per PIT tick; terminal count -> pulse + reload (periodic).
         else if(r_t0_running & w_t01_clk) begin
            if(r_t0_count <= 16'd1) begin
               r_timer0_irq <= 1'b1;
               r_t0_count   <= r_t0_load;
            end
            else
               r_t0_count <= r_t0_count - 16'd1;
         end
      end
   end
   assign timer0_irq = r_timer0_irq;


`ifdef ENABLE_IP28
   // ---- i8254 counter 1 -> Timer1 interrupt (INT3 Level3 / CPU IP5): counter 0's
   // twin, selected by SC1:SC0 = 01, loaded through tcnt1 = IOC byte 0xb7 (mask[7]) ----
   wire        w_pit_tcnt1_wr = sel & is_store & w_pit & mask[7];
   wire [7:0]  w_pit_tcnt1_in = wdata[63:56];   // tcnt1 = byte 7

   logic [15:0] r_t1_load, r_t1_count;
   logic        r_t1_wr_phase, r_t1_loading, r_t1_running;
   logic        r_timer1_irq;

   always_ff @(posedge clk) begin
      if(reset) begin
         r_t1_load     <= 16'd0;
         r_t1_count    <= 16'd0;
         r_t1_wr_phase <= 1'b0;
         r_t1_loading  <= 1'b0;
         r_t1_running  <= 1'b0;
         r_timer1_irq  <= 1'b0;
      end
      else begin
         r_timer1_irq <= 1'b0;
         if(w_pit_tcword_wr & (w_pit_tcword[7:6] == 2'b01)) begin
            r_t1_loading  <= 1'b1;
            r_t1_wr_phase <= 1'b0;
            r_t1_running  <= 1'b0;
         end
         if(w_pit_tcnt1_wr & r_t1_loading) begin
            if(r_t1_wr_phase == 1'b0) begin
               r_t1_load[7:0] <= w_pit_tcnt1_in;
               r_t1_wr_phase  <= 1'b1;
            end
            else begin
               r_t1_load[15:8] <= w_pit_tcnt1_in;
               r_t1_count      <= {w_pit_tcnt1_in, r_t1_load[7:0]};
               r_t1_wr_phase   <= 1'b0;
               r_t1_loading    <= 1'b0;
               r_t1_running    <= 1'b1;
            end
         end
         else if(r_t1_running & w_t01_clk) begin
            if(r_t1_count <= 16'd1) begin
               r_timer1_irq <= 1'b1;
               r_t1_count   <= r_t1_load;
            end
            else
               r_t1_count <= r_t1_count - 16'd1;
         end
      end
   end
   assign timer1_irq = r_timer1_irq;
`else
   assign timer1_irq = 1'b0;
`endif

   // (IOC2 interrupt/GIO-config registers not yet modeled: reads 0, writes absorbed.)
`ifdef VERILATOR
   // sim-only: every 8254 counter (re)load -- rare, and exactly what the OS programs
   always_ff @(posedge clk)
     begin
        if(!reset & w_pit_tcnt2_wr & r_t2_loading & r_t2_wr_phase)
          begin
             $display("[pit] ctr2 load %0d", {w_pit_tcnt2_in, r_t2_load[7:0]});
          end
        if(!reset & w_pit_tcnt0_wr & r_t0_loading & r_t0_wr_phase)
          begin
             $display("[pit] ctr0 load %0d", {w_pit_tcnt0_in, r_t0_load[7:0]});
          end
`ifdef ENABLE_IP28
        if(!reset & w_pit_tcnt1_wr & r_t1_loading & r_t1_wr_phase)
          begin
             $display("[pit] ctr1 load %0d", {w_pit_tcnt1_in, r_t1_load[7:0]});
          end
`endif
     end
`endif

endmodule // ioc
