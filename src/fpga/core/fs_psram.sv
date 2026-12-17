//============================================================================
//  Wolf Unit frame store on the Pocket's two CellularRAM PSRAMs
//
//  Serves the 64-bit Avalon-style port of wunit_vram (the MiSTer DDRAM port:
//  ddr_busy = waitrequest, burst count on the first beat, one read data
//  strobe per beat) from cram0 and cram1 run side by side as one 32-bit bus
//  in synchronous burst mode, clocked from clk_sys (96 MHz).
//
//    beat (64 bit, entries e3 e2 e1 e0) at beat address b (17 bits, 1 MB):
//      chip 0 word 2b = e0, word 2b+1 = e2
//      chip 1 word 2b = e1, word 2b+1 = e3
//    Both chips get the same address, control and timing; only DQ and the
//    byte masks differ. Die 0 (CE0#) of each chip only.
//
//  PSRAM setup: after 150 us (tPU) the BCR of both chips is written once,
//  asynchronously with CRE high (A[19:18] = 10b): synchronous burst,
//  fixed latency (no WAIT monitoring), latency code LC, continuous burst,
//  no wrap. CLK is held low until then. RCR stays at its default (full
//  array refresh); refresh is internal and needs CE# high at least every
//  tCEM = 4 us, which every burst gives (a burst here is <= 64 words).
//
//  Bursts: an Avalon burst is cut into PSRAM bursts that never cross a
//  2^CBL-beat (2^(CBL+1)-word) aligned block, so no burst crosses a PSRAM
//  row and fixed latency holds for the whole burst; CE# then goes high for
//  at least two clocks. Reads deliver one beat every 2 clocks; writes take
//  one beat every 2 clocks (busy is low in the clock where the second half
//  of a beat goes out, so ddr_din / ddr_be are held by the client for the
//  first half, as Avalon waitrequest guarantees).
//
//  Timing (t counts clk_sys cycles from the address cycle t = 0; anything
//  assigned in cycle t reaches the PSRAM at its CLK edge P(t), half a clk_sys
//  period later, because cram*_clk is clk_sys inverted through a DDIO):
//    write word k is assigned at t = WL + k     (sampled at P(LC+1+k))
//    read  word k is driven after P(LC+k), caught by the input register on
//          the second clk_sys edge after it (SDC multicycle 2) and used at
//          t = RCAP + k
//  (The FSM assigns these one clock ahead into core registers q_*; the I/O
//  registers ps_* copy them, so the pins move exactly as described.)
//  WL and RCAP are the knobs to check on hardware (like an SDRAM capture
//  phase); the defaults follow the datasheet's "code N (N+1 clocks)".
//
//  Copyright (C) 2026 - GPL-3.0-or-later
//============================================================================

`default_nettype none

module fs_psram #(
	parameter        LC     = 6,          // BCR latency code (fixed latency, <= 108 MHz)
	parameter        WL     = LC + 1,     // t of write word 0
	parameter        RCAP   = LC + 3,     // t at which read word 0 is in the input register
	parameter        CBL    = 5,          // log2 beats per PSRAM burst (32 beats = 64 words)
	parameter [15:0] BCR    = 16'h741F,   // sync, fixed, code 6, WAIT hi/during, 1/2 drive, no wrap, continuous
	parameter [14:0] TPU    = 15'd16383   // power-up wait in clocks (>= 150 us at 96 MHz)
) (
	input  wire        clk,
	input  wire        init,              // hold in power-up (PLL not locked)

	// wunit_vram port (Avalon burst master; address counts 64-bit beats)
	output reg         ddr_busy,
	input  wire  [7:0] ddr_burstcnt,
	input  wire [28:0] ddr_addr,
	output wire [63:0] ddr_dout,
	output reg         ddr_dout_ready,
	input  wire        ddr_rd,
	input  wire [63:0] ddr_din,
	input  wire  [7:0] ddr_be,
	input  wire        ddr_we,

	// both PSRAM chips (tristate and CLK DDIO in the top level)
	output reg   [5:0] ps_a,              // A[21:16]
	output reg  [31:0] ps_dq_o,           // {chip1, chip0}
	output reg         ps_dq_oe,
	input  wire [31:0] ps_dq_i,
	output reg         ps_adv_n,
	output reg         ps_ce_n,
	output reg         ps_oe_n,
	output reg         ps_we_n,
	output reg         ps_cre,
	output reg   [1:0] ps_ub_n,           // {chip1, chip0}
	output reg   [1:0] ps_lb_n,
	output reg         ps_clk_en          // let CLK run (after the BCR write)
);

localparam S_INIT = 3'd0;
localparam S_CFG  = 3'd1;
localparam S_IDLE = 3'd2;
localparam S_CMD  = 3'd3;
localparam S_RD   = 3'd4;
localparam S_WR   = 3'd5;
localparam S_GAP  = 3'd6;

reg   [2:0] st;
reg   [7:0] t;
reg  [14:0] icnt;
reg         is_wr;
reg  [16:0] ba;                       // beat address of the next PSRAM burst
reg   [7:0] rem;                      // beats left in the Avalon burst
reg   [CBL:0] n;                      // beats in this PSRAM burst
reg  [31:0] dq_in;                    // input register (fast input register)
reg  [31:0] rlo;                      // first word of the beat being read

// pin values one clock ahead, in core registers; the I/O-cell registers ps_*
// copy them, so nothing but a plain register feeds an output pad. All pin
// timing below is written as before (t = cycle in which q_* is assigned);
// only the read capture, which looks at the pins, is one clock later (RCI).
reg   [5:0] q_a;
reg  [31:0] q_dq_o;
reg         q_clk_en;
reg         q_dq_oe, q_adv_n, q_ce_n, q_oe_n, q_we_n, q_cre;
reg   [1:0] q_ub_n, q_lb_n;
always @(posedge clk) begin
	ps_a     <= q_a;
	ps_dq_o  <= q_dq_o;
	ps_dq_oe <= q_dq_oe;
	ps_adv_n <= q_adv_n;
	ps_ce_n  <= q_ce_n;
	ps_oe_n  <= q_oe_n;
	ps_we_n  <= q_we_n;
	ps_cre   <= q_cre;
	ps_ub_n  <= q_ub_n;
	ps_lb_n  <= q_lb_n;
	ps_clk_en <= q_clk_en;
end
localparam RCI = RCAP + 1;            // read word 0 in dq_in, counted in q_* time

// burst end points (set in the address cycle) and the write word phase
reg   [7:0] e1, e2;                   // write: last word / CE# high;  read: CE# high / done
reg         w_on, w_odd;              // a write word is assigned this cycle / it is word 2m+1

always @(posedge clk) dq_in <= ps_dq_i;

// beat = {word 1, word 0}, word = {chip 1, chip 0}
assign ddr_dout = {dq_in, rlo};

// this PSRAM burst: up to the end of the 2^CBL-beat block
wire [CBL:0] room  = {1'b1, {CBL{1'b0}}} - {1'b0, ba[CBL-1:0]};
wire [CBL:0] nnext = (rem < {{(7-CBL){1'b0}}, room}) ? rem[CBL:0] : room;

// phase of the data words within this burst
wire  [7:0] nwn  = 8'(nnext) << 1;      // words in the burst being started
wire  [7:0] nw   = 8'(n) << 1;          // words in this burst
wire  [7:0] tr   = t - 8'(RCI);
wire        r_on = (t >= 8'(RCI)) && (tr < nw);

initial begin
	st = S_INIT; icnt = 15'd0;
	ddr_busy = 1'b1; ddr_dout_ready = 1'b0;
	q_ce_n = 1'b1; q_adv_n = 1'b1; q_oe_n = 1'b1; q_we_n = 1'b1; q_cre = 1'b0;
	q_ub_n = 2'b11; q_lb_n = 2'b11; q_dq_oe = 1'b0; q_clk_en = 1'b0; ps_clk_en = 1'b0;
end

always @(posedge clk) begin
	ddr_busy       <= 1'b1;
	ddr_dout_ready <= 1'b0;
	t              <= t + 8'd1;

	if (init) begin
		st        <= S_INIT;
		icnt      <= 15'd0;
		q_ce_n   <= 1'b1;
		q_adv_n  <= 1'b1;
		q_oe_n   <= 1'b1;
		q_we_n   <= 1'b1;
		q_cre    <= 1'b0;
		q_dq_oe  <= 1'b0;
		q_clk_en <= 1'b0;
	end
	else case (st)
		// ---- tPU, then the asynchronous BCR write (CRE, A[19:18] = 10b) ----
		S_INIT: begin
			icnt <= icnt + 15'd1;
			t    <= 8'd0;
			if (icnt == TPU) begin
				st       <= S_CFG;
				q_ce_n  <= 1'b0;
				q_adv_n <= 1'b0;
				q_we_n  <= 1'b0;
				q_cre   <= 1'b1;
				q_a     <= 6'b001000;      // A19 = 1, A18 = 0: BCR
				q_dq_o  <= {BCR, BCR};     // value on A[15:0] (held through WE# high)
				q_dq_oe <= 1'b1;
			end
		end

		S_CFG: begin
			if (t == 8'd1)  q_adv_n <= 1'b1;           // tVP >= 5 ns
			if (t == 8'd9)  q_we_n <= 1'b1;            // tWP >= 45 ns, tAW >= 70 ns: BCR latched
			if (t == 8'd10) q_ce_n <= 1'b1;
			if (t == 8'd11) begin
				q_cre    <= 1'b0;
				q_dq_oe  <= 1'b0;
				q_clk_en <= 1'b1;
				st        <= S_IDLE;
			end
		end

		// ---- Avalon command ----
		S_IDLE: begin
			ba    <= ddr_addr[16:0];
			rem   <= ddr_burstcnt;
			is_wr <= ddr_we;
			if (ddr_rd) ddr_busy <= 1'b0;                // read command taken next clock
			if (ddr_rd | ddr_we) st <= S_CMD;
		end

		// ---- address cycle of one PSRAM burst (t = 0) ----
		S_CMD: begin
			n        <= nnext;
			t        <= 8'd1;
			e1       <= is_wr ? 8'(WL) + nwn - 8'd1 : 8'(RCAP) + nwn - 8'd2;
			e2       <= is_wr ? 8'(WL) + nwn        : 8'(RCI)  + nwn - 8'd1;
			w_on     <= 1'b0;
			w_odd    <= 1'b0;
			q_ce_n  <= 1'b0;
			q_adv_n <= 1'b0;
			q_we_n  <= ~is_wr;
			q_a     <= {4'd0, ba[16:15]};
			q_dq_o  <= {2{ba[14:0], 1'b0}};
			q_dq_oe <= 1'b1;
			q_ub_n  <= 2'b00;
			q_lb_n  <= 2'b00;
			st       <= is_wr ? S_WR : S_RD;
		end

		S_RD: begin
			if (t == 8'd1) begin
				q_adv_n <= 1'b1;
				q_dq_oe <= 1'b0;
				q_oe_n  <= 1'b0;
			end
			// word k: even -> hold it, odd -> it is in dq_in next to rlo
			if (r_on && !tr[0]) begin
				rlo            <= dq_in;
				ddr_dout_ready <= 1'b1;
			end
			// CE# high once the last word is in the input register
			if (t == e1) begin
				q_ce_n <= 1'b1;
				q_oe_n <= 1'b1;
			end
			if (t == e2) st <= S_GAP;
		end

		S_WR: begin
			if (t == 8'd1) q_adv_n <= 1'b1;
			// w_on is high for t = WL .. e1, w_odd on every second of those
			if (t == 8'(WL) - 8'd1) w_on <= 1'b1;
			if (t == e1)            w_on <= 1'b0;
			w_odd <= w_on & ~w_odd;
			if (w_on) begin
				if (!w_odd) begin
					q_dq_o  <= {ddr_din[31:16], ddr_din[15:0]};
					q_ub_n  <= ~{ddr_be[3], ddr_be[1]};
					q_lb_n  <= ~{ddr_be[2], ddr_be[0]};
					ddr_busy <= 1'b0;                    // beat taken with its second half
				end
				else begin
					q_dq_o <= {ddr_din[63:48], ddr_din[47:32]};
					q_ub_n <= ~{ddr_be[7], ddr_be[5]};
					q_lb_n <= ~{ddr_be[6], ddr_be[4]};
				end
			end
			if (t == e2) begin
				q_ce_n  <= 1'b1;
				q_we_n  <= 1'b1;
				q_dq_oe <= 1'b0;
				q_ub_n  <= 2'b11;
				q_lb_n  <= 2'b11;
				st       <= S_GAP;
			end
		end

		// ---- CE# high (tCBPH) and bus turnaround; next burst or idle ----
		S_GAP: begin
			q_ce_n <= 1'b1;
			q_we_n <= 1'b1;
			ba      <= ba + {{(16-CBL){1'b0}}, n};
			rem     <= rem - {{(7-CBL){1'b0}}, n};
			st      <= (rem == {{(7-CBL){1'b0}}, n}) ? S_IDLE : S_CMD;
		end

		default: st <= S_IDLE;
	endcase
end

endmodule

`default_nettype wire
