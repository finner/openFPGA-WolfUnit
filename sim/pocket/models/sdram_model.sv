//============================================================================
//  sdram_model - the Analogue Pocket's SDRAM chip on its pins (simulation)
//
//  Alliance AS4C32M16MSA-6BIN, 512 Mbit mobile SDR SDRAM, 32M x 16:
//  4 banks (BA1:0), 8192 rows (A12:0), 1024 columns (A9:0), A10 = auto
//  precharge / precharge-all, DQML/DQMH byte masks.
//
//  Cycle model on the chip's own clock (the dram_clk pin): commands are taken
//  on its rising edge. Read data for an edge is driven on the following
//  falling edge of dram_clk, i.e. half a clock later (tAC is 5.5 ns at
//  96 MHz, 5.2 ns is half a clock), and held for one clock: a controller that
//  samples it one clock plus half a clock after the CAS latency edge (as
//  sdram.sv does with dram_clk = ~clk_sys) sees the right word, which is what
//  the SDC's multicycle on the read path assumes (data valid from tAC after
//  edge n to tOH after edge n+1, plus the board's round trip).
//
//  Checks (datasheet -6 column, Rev 1.0 Dec 2017), each reported once per
//  kind with a count at the end (final report via report()):
//   - power-up: 200 us of clock before the first command, PRECHARGE ALL,
//     two AUTO REFRESH, MRS (and EMRS: a warning if never written) before
//     the first ACTIVE; MRS fields (CL, burst length, write burst mode)
//   - tRCD 18, tRP 18, tRC 60, tRAS 48, tRRD 12, tRFC 80, tWR 15 /
//     tDAL 5 clk, tMRD 2 clk, refresh interval (every refresh within
//     7.8125 us of the last one; tREF 64 ms / 8192)
//   - READ/WRITE to a closed bank, ACTIVE to an open bank, CL1/CL2 above
//     their maximum clock, DQ contention (the controller driving DQ while
//     the chip does)
//
//  The memory is 64 MB; mem[] is indexed {bank, row, column}. The testbench
//  reaches it by hierarchical name for preloads and checks.
//
//  Copyright (C) 2026 - GPL-3.0-or-later
//============================================================================
`timescale 1ns/1ps

module sdram_model #(
	parameter real T_RCD  = 18.0,
	parameter real T_RP   = 18.0,
	parameter real T_RC   = 60.0,
	parameter real T_RAS  = 48.0,
	parameter real T_RRD  = 12.0,
	parameter real T_RFC  = 80.0,   // AC table; the IDD5 row of the same datasheet says 138 ns
	parameter real T_WR   = 15.0,
	parameter real T_REFI = 7812.5,
	parameter real T_INIT = 200000.0,
	parameter      VERBOSE = 1
)
(
	input         clk,        // dram_clk pin
	input         cke,
	input  [12:0] a,
	input   [1:0] ba,
	inout  [15:0] dq,
	input   [1:0] dqm,        // {DQMH, DQML}
	input         ras_n,
	input         cas_n,
	input         we_n,
	input         ctl_dq_oe   // the controller is driving DQ (for the contention check; tie 0 if unknown)
);

// ------------------------------------------------------------------ storage
logic [15:0] mem [0:(1<<25)-1] /* verilator public */;

// ------------------------------------------------------------------ state
reg  [12:0] mode_reg  = 13'h1FFF;
reg  [12:0] emode_reg = 13'h1FFF;
reg         mrs_done = 0, emrs_done = 0, pall_done = 0;
integer     init_refreshes = 0;
reg         initialised = 0;
real        t_first_clk = -1.0;

reg  [12:0] row      [0:3];
reg   [3:0] open_b   = 4'b0000;
real        t_act    [0:3];     // last ACTIVE per bank
real        t_pre    [0:3];     // when the bank's (auto) precharge started
real        t_wr_end [0:3];     // last write data per bank
real        t_last_act = -1.0e9, t_last_ref = -1.0e9, t_last_mrs = -1.0e9, t_prev_clk = -1.0, t_clk = 0.0;
real        period = 10.0;
integer     n_ref = 0, n_act = 0, n_rd = 0, n_wr = 0;
real        max_refi = 0.0;

// pending auto precharge per bank: at clock count ap_at[b] the bank closes
integer     clkn = 0;
integer     ap_at [0:3];
reg   [3:0] ap_pend = 4'b0000;

// read pipeline: word due at clock edge n (index by n mod 16)
reg  [15:0] rd_data [0:15];
reg  [15:0] rd_due  = 16'h0;   // bit (n mod 16): a word is due at edge n
reg  [15:0] rd_mask = 16'h0;   // DQM had the word masked (read DQM latency 2)
reg  [15:0] dq_drv;
reg         dq_en = 0;
reg  [15:0] dq_drv_n;
reg         dq_en_n = 0;

assign dq = dq_en ? dq_drv : 16'hzzzz;

// ------------------------------------------------------------------ errors
integer err_count [0:31];
integer total_errors = 0, total_warnings = 0;
initial for (int i = 0; i < 32; i++) err_count[i] = 0;

task automatic err(input integer kind, input string msg, input bit warn = 0);
	err_count[kind] = err_count[kind] + 1;
	if (warn) total_warnings++; else total_errors++;
	if (err_count[kind] <= 3 && VERBOSE)
		$display("[%0t] SDRAM %s: %s%s", $time, warn ? "WARNING" : "ERROR", msg,
		         err_count[kind] == 3 ? " (further ones of this kind not shown)" : "");
endtask

function automatic integer burst_len();
	case (mode_reg[2:0])
		3'd0: return 1; 3'd1: return 2; 3'd2: return 4; 3'd3: return 8;
		default: return 4;
	endcase
endfunction
function automatic integer cas_lat();
	return mode_reg[6:4];
endfunction

// ------------------------------------------------------------------ command decode
localparam [2:0] C_NOP = 3'b111, C_ACT = 3'b011, C_RD = 3'b101, C_WR = 3'b100,
                 C_PRE = 3'b010, C_REF = 3'b001, C_MRS = 3'b000, C_BST = 3'b110;

integer b;
wire [2:0] cmd = {ras_n, cas_n, we_n};

always @(posedge clk) begin
	t_prev_clk = t_clk;
	t_clk = $realtime;
	if (t_first_clk < 0.0) t_first_clk = t_clk;
	if (t_prev_clk > 0.0 && clkn > 4) period = t_clk - t_prev_clk;
	clkn = clkn + 1;

	// auto precharges that start at this edge
	for (b = 0; b < 4; b++)
		if (ap_pend[b] && clkn >= ap_at[b]) begin
			ap_pend[b] = 1'b0;
			open_b[b] = 1'b0;
			if (t_clk - t_act[b] < T_RAS - 0.01)
				err(1, $sformatf("bank %0d auto precharge %.2f ns after ACTIVE < tRAS %.1f", b, t_clk - t_act[b], T_RAS));
			t_pre[b] = t_clk;
		end

	if (cke && cmd != C_NOP && cmd != C_BST) begin
		if (!initialised && t_clk - t_first_clk < T_INIT)
			err(2, $sformatf("command %b %.1f us after the clock started (power-up wait %.0f us)", cmd, (t_clk - t_first_clk) / 1000.0, T_INIT / 1000.0));
		case (cmd)
		C_MRS: begin
			if (open_b != 0 || ap_pend != 0) err(3, "MRS with a bank open");
			if (ba == 2'b00) begin
				mode_reg = a; mrs_done = 1;
				if (VERBOSE) $display("[%0t] SDRAM MRS %h: CL %0d, BL %0d, %s, write burst %s", $time, a, a[6:4], burst_len(),
				                     a[3] ? "interleaved" : "sequential", a[9] ? "single" : "programmed");
				if (a[12:10] != 0 || a[8:7] != 0) err(4, $sformatf("MRS reserved bits set: %h", a));
				if (a[6:4] != 3'd3 && a[6:4] != 3'd2 && a[6:4] != 3'd1) err(4, $sformatf("MRS CAS latency %0d illegal", a[6:4]));
			end
			else if (ba == 2'b10) begin
				emode_reg = a; emrs_done = 1;
				if (VERBOSE) $display("[%0t] SDRAM EMRS %h: PASR %b, drive strength %b", $time, a, a[2:0], a[7:5]);
				if (a[12:8] != 0 || a[4:3] != 0) err(4, $sformatf("EMRS reserved bits set: %h", a));
			end
			else err(4, $sformatf("mode register set with BA %b", ba));
			if (t_clk - t_last_mrs < 2 * period - 0.01) err(5, "tMRD: two mode register sets closer than 2 clocks");
			t_last_mrs = t_clk;
		end
		C_REF: begin
			if (open_b != 0 || ap_pend != 0) err(6, "AUTO REFRESH with a bank open");
			for (b = 0; b < 4; b++) if (t_clk - t_pre[b] < T_RP - 0.01) err(7, $sformatf("AUTO REFRESH %.2f ns after precharge of bank %0d < tRP", t_clk - t_pre[b], b));
			if (t_clk - t_last_ref < T_RFC - 0.01) err(8, $sformatf("AUTO REFRESH %.2f ns after the last one < tRFC %.0f", t_clk - t_last_ref, T_RFC));
			if (initialised) begin
				if (t_clk - t_last_ref > max_refi && n_ref > init_refreshes + 1) max_refi = t_clk - t_last_ref;
				if (t_clk - t_last_ref > T_REFI && n_ref > init_refreshes + 1) err(9, $sformatf("refresh interval %.1f ns > %.1f", t_clk - t_last_ref, T_REFI), 1);
			end
			else init_refreshes++;
			t_last_ref = t_clk;
			n_ref++;
		end
		C_PRE: begin
			for (b = 0; b < 4; b++)
				if (a[10] || ba == b[1:0]) begin
					if (open_b[b] && t_clk - t_act[b] < T_RAS - 0.01) err(1, $sformatf("PRECHARGE bank %0d %.2f ns after ACTIVE < tRAS", b, t_clk - t_act[b]));
					if (open_b[b] && t_clk - t_wr_end[b] < T_WR - 0.01) err(10, "PRECHARGE before tWR");
					if (open_b[b]) t_pre[b] = t_clk;
					open_b[b] = 1'b0;
				end
			if (!initialised && a[10]) pall_done = 1;
		end
		C_ACT: begin
			if (!initialised) begin
				if (!pall_done) err(11, "ACTIVE before the power-up PRECHARGE ALL");
				if (init_refreshes < 2) err(11, $sformatf("ACTIVE after %0d power-up AUTO REFRESH (2 needed)", init_refreshes));
				if (!mrs_done) err(11, "ACTIVE before the mode register was set");
				if (!emrs_done) err(12, "ACTIVE before the extended mode register was set (drive strength / PASR power up undefined)", 1);
				initialised = 1;
				if (VERBOSE) $display("[%0t] SDRAM initialised: first ACTIVE %.1f us after the clock started", $time, (t_clk - t_first_clk) / 1000.0);
			end
			if (open_b[ba] || ap_pend[ba]) err(13, $sformatf("ACTIVE to open bank %0d", ba));
			if (t_clk - t_act[ba] < T_RC - 0.01) err(14, $sformatf("tRC: ACTIVE bank %0d %.2f ns after its last ACTIVE", ba, t_clk - t_act[ba]));
			if (t_clk - t_pre[ba] < T_RP - 0.01) err(15, $sformatf("tRP: ACTIVE bank %0d %.2f ns after its precharge", ba, t_clk - t_pre[ba]));
			if (t_clk - t_wr_end[ba] < 5 * period - 0.01 && t_wr_end[ba] > t_act[ba]) err(16, $sformatf("tDAL: ACTIVE bank %0d %.2f ns after its write", ba, t_clk - t_wr_end[ba]));
			if (t_clk - t_last_act < T_RRD - 0.01) err(17, "tRRD");
			if (t_clk - t_last_ref < T_RFC - 0.01) err(8, $sformatf("ACTIVE %.2f ns after AUTO REFRESH < tRFC %.0f", t_clk - t_last_ref, T_RFC));
			row[ba] = a; open_b[ba] = 1'b1; t_act[ba] = t_clk; t_last_act = t_clk;
			n_act++;
		end
		C_RD, C_WR: begin
			automatic integer bl = (cmd == C_WR && mode_reg[9]) ? 1 : burst_len();
			automatic integer cl = cas_lat();
			automatic logic [24:0] base = {ba, row[ba], a[9:0]};
			if (!open_b[ba] || ap_pend[ba]) err(18, $sformatf("%s to closed bank %0d", cmd == C_RD ? "READ" : "WRITE", ba));
			if (t_clk - t_act[ba] < T_RCD - 0.01) err(19, $sformatf("tRCD: %s %.2f ns after ACTIVE", cmd == C_RD ? "READ" : "WRITE", t_clk - t_act[ba]));
			if (cl == 2 && period < 12.0 - 0.01) err(20, $sformatf("CL2 at a %.2f ns clock (needs >= 12 ns)", period));
			if (cl == 1 && period < 20.0 - 0.01) err(20, "CL1 above 50 MHz");
			if (cmd == C_RD) begin
				for (int k = 0; k < bl; k++) begin
					automatic logic [24:0] w = (base & ~25'(bl - 1)) | ((base + k) & 25'(bl - 1));
					automatic integer due = clkn + cl - 1 + k;     // edge (counting this one as clkn) after which the word goes out
					rd_data[due % 16] = mem[w];
					rd_due[due % 16]  = 1'b1;
				end
				n_rd++;
				if (a[10]) begin ap_pend[ba] = 1'b1; ap_at[ba] = clkn + bl; end
			end
			else begin
				if (!dqm[0]) mem[base][7:0]  = dq[7:0];
				if (!dqm[1]) mem[base][15:8] = dq[15:8];
				t_wr_end[ba] = t_clk;
				n_wr++;
				// write with auto precharge: precharge starts tWR after the last data
				if (a[10]) begin ap_pend[ba] = 1'b1; ap_at[ba] = clkn + integer'($ceil((T_WR - 0.01) / period)); end
				if (bl > 1) err(22, "write bursts are not modelled", 1);
			end
		end
		default: ;
		endcase
	end

	// read DQM latency 2: the mask for the word out at edge n+2 is sampled at edge n
	rd_mask[(clkn + 1) % 16] = (dqm != 2'b00);

	// the word for this edge goes on the pins half a clock later (negedge)
	dq_en_n  = rd_due[clkn % 16] && !rd_mask[clkn % 16];
	dq_drv_n = rd_data[clkn % 16];
	rd_due[clkn % 16] = 1'b0;
end

always @(negedge clk) begin
	dq_en  <= dq_en_n;
	dq_drv <= dq_drv_n;
end

// contention: the chip drives while the controller does
always @(posedge clk) if (dq_en && ctl_dq_oe) err(23, "DQ contention (controller and SDRAM both driving)");

// ------------------------------------------------------------------ report
function automatic void report();
	$display("SDRAM model: %0d ACTIVE, %0d READ, %0d WRITE, %0d AUTO REFRESH; longest refresh interval %.1f ns; %0d errors, %0d warnings",
	         n_act, n_rd, n_wr, n_ref, max_refi, total_errors, total_warnings);
	for (int i = 0; i < 32; i++) if (err_count[i] != 0) $display("  SDRAM check %0d: %0d times", i, err_count[i]);
endfunction

initial begin
	for (int i = 0; i < 4; i++) begin t_act[i] = -1.0e9; t_pre[i] = -1.0e9; t_wr_end[i] = -1.0e9; ap_at[i] = 0; row[i] = 0; end
end

endmodule
