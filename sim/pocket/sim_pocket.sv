//============================================================================
//  sim_pocket - the whole Pocket top level (core_top) on a simulated Pocket
//
//  core_top runs as in the FPGA, with:
//   - clk_74a / clk_74b at 74.25 MHz and the core PLL replaced by a model
//     with the same ratios and phases (models/altera_sim.sv)
//   - the SDRAM chip on the dram_* pins (models/sdram_model.sv, cycle model
//     with the datasheet's timing checks)
//   - the two PSRAMs on cram0_* / cram1_* (models/psram_model.v, the timed
//     pin model; the PSRAM bench's board delays folded into its timing)
//   - the APF host on the bridge bus: a script (+script=FILE, written by
//     run.py) of host commands, bridge writes, data slot loads and reads
//     with the real bridge's timing: one write every +wr_cycles clk_74a
//     cycles, reads buffered by one word (a read returns the data of the
//     PREVIOUS read strobe, as io_bridge_peripheral does)
//   - capture of video_rgb / de / hs / vs (frames as xRGB .rgb + .ppm) and
//     of the I2S pins (WAV, 48 kHz stereo)
//
//  Plusargs: +script=FILE +outdir=DIR +frames=LIST +every=N +wav=FILE
//            +wr_cycles=N +rd_gap=N +preload (data slot 1 written straight
//            into the SDRAM model except the first +bridge_kb KB)
//            +press=FRAME:KEYHEX:LEN (pad 1 keys, repeatable up to 8 times)
//            +timeout_ms=N (simulated) +hb_ms=N (status poll interval)
//
//  Hierarchical names into core_top (change here if the top is reworked):
//    `SDRAM_OE  the SDRAM controller's DQ output enable (contention check)
//    `BOARD_RESET  the board's reset: frames are numbered from its release
//               (like the board simulation's), Reset Exit times are logged too
//
//  Copyright (C) 2026 - GPL-3.0-or-later
//============================================================================
`timescale 1ns/1ps

`ifndef SDRAM_OE
 `define SDRAM_OE dut.sdram.dq_oe
`endif
`ifndef BOARD_RESET
 `define BOARD_RESET dut.reset
`endif

module sim_pocket;

import "DPI-C" function void   dpi_cap_setup(input string odir, input string flist, input int every);
import "DPI-C" function void   dpi_cap_pixel(input int rgb);
import "DPI-C" function void   dpi_cap_line();
import "DPI-C" function int    dpi_cap_frame(input int frame_no);
import "DPI-C" function int    dpi_cap_width();
import "DPI-C" function void   dpi_wav_open(input string path);
import "DPI-C" function void   dpi_wav_sample(input int l, input int r);
import "DPI-C" function void   dpi_wav_close();
import "DPI-C" function void   dpi_raw_open(input string path);
import "DPI-C" function void   dpi_raw_byte(input int b);
import "DPI-C" function void   dpi_raw_close();
import "DPI-C" function real   dpi_wall();

parameter real TCLKD = 4.0;    // cram clock pin delay
parameter real TOUT  = 2.0;    // FPGA output register to PSRAM pin
parameter real TIN   = 1.0;    // PSRAM pin to FPGA input register

// ------------------------------------------------------------------ clocks
reg clk_74a = 0, clk_74b = 0;
always #6.734 clk_74a = ~clk_74a;
initial begin #2.5; forever #6.734 clk_74b = ~clk_74b; end

// ------------------------------------------------------------------ pins
wire [7:0]  cart_tran_bank2, cart_tran_bank3, cart_tran_bank1;
wire [7:4]  cart_tran_bank0;
wire        cart_tran_bank2_dir, cart_tran_bank3_dir, cart_tran_bank1_dir, cart_tran_bank0_dir;
wire        cart_tran_pin30, cart_tran_pin30_dir, cart_pin30_pwroff_reset, cart_tran_pin31, cart_tran_pin31_dir;
wire        port_ir_tx, port_ir_rx_disable;
wire        port_tran_si, port_tran_si_dir, port_tran_so, port_tran_so_dir, port_tran_sck, port_tran_sck_dir, port_tran_sd, port_tran_sd_dir;

wire [21:16] cram0_a, cram1_a;
wire [15:0]  cram0_dq, cram1_dq;
wire         cram0_clk, cram0_adv_n, cram0_cre, cram0_ce0_n, cram0_ce1_n, cram0_oe_n, cram0_we_n, cram0_ub_n, cram0_lb_n;
wire         cram1_clk, cram1_adv_n, cram1_cre, cram1_ce0_n, cram1_ce1_n, cram1_oe_n, cram1_we_n, cram1_ub_n, cram1_lb_n;

wire [12:0] dram_a;
wire  [1:0] dram_ba;
wire [15:0] dram_dq;
wire  [1:0] dram_dqm;
wire        dram_clk, dram_cke, dram_ras_n, dram_cas_n, dram_we_n;

wire [16:0] sram_a;
wire [15:0] sram_dq;
wire        sram_oe_n, sram_we_n, sram_ub_n, sram_lb_n;
wire        dbg_tx, user1, aux_sda, aux_scl, vpll_feed;

wire [23:0] video_rgb;
wire        video_rgb_clock, video_rgb_clock_90, video_de, video_skip, video_vs, video_hs;
wire        audio_mclk, audio_dac, audio_lrck;

wire        bridge_endian_little;
reg  [31:0] bridge_addr = 0, bridge_wr_data = 0;
reg         bridge_rd = 0, bridge_wr = 0;
wire [31:0] bridge_rd_data;

reg  [31:0] cont1_key = 0, cont2_key = 0;

core_top dut (
	.clk_74a(clk_74a), .clk_74b(clk_74b),
	.cart_tran_bank2(cart_tran_bank2), .cart_tran_bank2_dir(cart_tran_bank2_dir),
	.cart_tran_bank3(cart_tran_bank3), .cart_tran_bank3_dir(cart_tran_bank3_dir),
	.cart_tran_bank1(cart_tran_bank1), .cart_tran_bank1_dir(cart_tran_bank1_dir),
	.cart_tran_bank0(cart_tran_bank0), .cart_tran_bank0_dir(cart_tran_bank0_dir),
	.cart_tran_pin30(cart_tran_pin30), .cart_tran_pin30_dir(cart_tran_pin30_dir),
	.cart_pin30_pwroff_reset(cart_pin30_pwroff_reset),
	.cart_tran_pin31(cart_tran_pin31), .cart_tran_pin31_dir(cart_tran_pin31_dir),
	.port_ir_rx(1'b1), .port_ir_tx(port_ir_tx), .port_ir_rx_disable(port_ir_rx_disable),
	.port_tran_si(port_tran_si), .port_tran_si_dir(port_tran_si_dir),
	.port_tran_so(port_tran_so), .port_tran_so_dir(port_tran_so_dir),
	.port_tran_sck(port_tran_sck), .port_tran_sck_dir(port_tran_sck_dir),
	.port_tran_sd(port_tran_sd), .port_tran_sd_dir(port_tran_sd_dir),
	.cram0_a(cram0_a), .cram0_dq(cram0_dq), .cram0_wait(1'b0), .cram0_clk(cram0_clk), .cram0_adv_n(cram0_adv_n),
	.cram0_cre(cram0_cre), .cram0_ce0_n(cram0_ce0_n), .cram0_ce1_n(cram0_ce1_n), .cram0_oe_n(cram0_oe_n),
	.cram0_we_n(cram0_we_n), .cram0_ub_n(cram0_ub_n), .cram0_lb_n(cram0_lb_n),
	.cram1_a(cram1_a), .cram1_dq(cram1_dq), .cram1_wait(1'b0), .cram1_clk(cram1_clk), .cram1_adv_n(cram1_adv_n),
	.cram1_cre(cram1_cre), .cram1_ce0_n(cram1_ce0_n), .cram1_ce1_n(cram1_ce1_n), .cram1_oe_n(cram1_oe_n),
	.cram1_we_n(cram1_we_n), .cram1_ub_n(cram1_ub_n), .cram1_lb_n(cram1_lb_n),
	.dram_a(dram_a), .dram_ba(dram_ba), .dram_dq(dram_dq), .dram_dqm(dram_dqm), .dram_clk(dram_clk),
	.dram_cke(dram_cke), .dram_ras_n(dram_ras_n), .dram_cas_n(dram_cas_n), .dram_we_n(dram_we_n),
	.sram_a(sram_a), .sram_dq(sram_dq), .sram_oe_n(sram_oe_n), .sram_we_n(sram_we_n), .sram_ub_n(sram_ub_n), .sram_lb_n(sram_lb_n),
	.vblank(1'b0), .dbg_tx(dbg_tx), .dbg_rx(1'b1), .user1(user1), .user2(1'b0),
	.aux_sda(aux_sda), .aux_scl(aux_scl), .vpll_feed(vpll_feed),
	.video_rgb(video_rgb), .video_rgb_clock(video_rgb_clock), .video_rgb_clock_90(video_rgb_clock_90),
	.video_de(video_de), .video_skip(video_skip), .video_vs(video_vs), .video_hs(video_hs),
	.audio_mclk(audio_mclk), .audio_adc(1'b0), .audio_dac(audio_dac), .audio_lrck(audio_lrck),
	.bridge_endian_little(bridge_endian_little), .bridge_addr(bridge_addr), .bridge_rd(bridge_rd),
	.bridge_rd_data(bridge_rd_data), .bridge_wr(bridge_wr), .bridge_wr_data(bridge_wr_data),
	.cont1_key(cont1_key), .cont2_key(cont2_key), .cont3_key(32'd0), .cont4_key(32'd0),
	.cont1_joy(32'h80808080), .cont2_joy(32'h80808080), .cont3_joy(32'h80808080), .cont4_joy(32'h80808080),
	.cont1_trig(16'd0), .cont2_trig(16'd0), .cont3_trig(16'd0), .cont4_trig(16'd0)
);

// ------------------------------------------------------------------ SDRAM
sdram_model sdr (
	.clk(dram_clk), .cke(dram_cke), .a(dram_a), .ba(dram_ba), .dq(dram_dq), .dqm(dram_dqm),
	.ras_n(dram_ras_n), .cas_n(dram_cas_n), .we_n(dram_we_n), .ctl_dq_oe(`SDRAM_OE)
);

// ------------------------------------------------------------------ PSRAMs
// The board delays of the PSRAM bench (agents/a5: cram clock pin TCLKD after the
// inverted clk_sys edge, FPGA outputs TOUT, inputs TIN) are folded into the
// model's access time and output hold, so no delayed nets are needed (delayed
// continuous assignments cost a coroutine per evaluation in Verilator):
// commands are still sampled on the edge after the one that launched them, and
// read data reaches the FPGA register TCLKD + tACLK + TIN after the cram_clk
// edge and changes TCLKD + tKOH + TIN after the next one.
psram_model #(.TACLK(TCLKD + 6.0 + TIN), .TKOH(TCLKD + 2.0 + TIN)) m0 (
	.clk(cram0_clk), .a(cram0_a), .dq(cram0_dq), .adv_n(cram0_adv_n), .ce_n(cram0_ce0_n), .oe_n(cram0_oe_n),
	.we_n(cram0_we_n), .cre(cram0_cre), .ub_n(cram0_ub_n), .lb_n(cram0_lb_n));
psram_model #(.TACLK(TCLKD + 6.0 + TIN), .TKOH(TCLKD + 2.0 + TIN)) m1 (
	.clk(cram1_clk), .a(cram1_a), .dq(cram1_dq), .adv_n(cram1_adv_n), .ce_n(cram1_ce0_n), .oe_n(cram1_oe_n),
	.we_n(cram1_we_n), .cre(cram1_cre), .ub_n(cram1_ub_n), .lb_n(cram1_lb_n));
// both dies of a chip must never be selected together
always @(negedge cram0_ce0_n) if (!cram0_ce1_n || !cram1_ce1_n) begin $display("[%0t] ERROR: PSRAM CE0# and CE1# both low", $time); errors++; end

// ------------------------------------------------------------------ settings
string  outdir = ".", frames_list = "", script = "", wav_path = "";
integer every = 0, wr_cycles = 64, rd_gap = 80, bridge_kb = 64, timeout_ms = 3000, hb_ms = 50;
bit     preload = 0;
integer errors = 0;

// ------------------------------------------------------------------ video capture
bit      running = 0;          // after Reset Exit
integer  frame_no = 0;         // video_vs pulses since the board left reset
bit      brd_run = 0;          // the board is out of reset
real     t_board = 0.0;
wire     board_reset = `BOARD_RESET;
always @(negedge board_reset) begin
	brd_run = 1; frame_no = 0; t_board = $realtime;
	$display("[%0t] board reset released (%.2f ms after Reset Exit%s)", $time, ($realtime - t_reset_exit) / 1.0e6, running ? "" : "; before it");
end
always @(posedge board_reset) if (brd_run) begin brd_run = 0; $display("[%0t] board reset asserted again", $time); end
integer  frame_px = 0, frames_good = 0;
real     t_reset_exit = 0.0;
reg      hs_q = 0, de_q = 0;
always @(negedge video_rgb_clock) begin
	if (video_de) dpi_cap_pixel(video_rgb);
	if (!video_de && de_q) dpi_cap_line();      // a line ends where DE falls
	de_q = video_de;
	if (video_vs) begin
		frame_px = dpi_cap_frame(brd_run ? frame_no + 1 : 0);
		if (brd_run) begin
			frame_no = frame_no + 1;
			if (frame_px > 0) frames_good++;
			if (frame_no <= 3 || frame_no % 10 == 0)
				$display("[%0t] frame %0d: %0d pixels (%0d wide), %.1f ms after board reset, wall %.0f s",
				         $time, frame_no, frame_px, dpi_cap_width(), ($realtime - t_board) / 1.0e6, dpi_wall());
		end
	end
	hs_q = video_hs;
end

// ------------------------------------------------------------------ I2S capture (SCLK = MCLK / 4)
integer mclk_n = 0, bitn = 0;
reg     lrck_q = 0;
reg [15:0] sh = 0, left = 0;
bit     wav_on = 0;
always @(posedge audio_mclk) if (wav_on) begin
	if (audio_lrck != lrck_q) begin
		// one channel ended: bits 1..16 after its LRCK edge were the sample (I2S)
		if (lrck_q == 1'b0) left = sh; else dpi_wav_sample($signed(left), $signed(sh));
		mclk_n = 0; bitn = 0; sh = 0;
		lrck_q = audio_lrck;
	end
	if (mclk_n % 4 == 2) begin
		if (bitn >= 1 && bitn <= 16) sh = {sh[14:0], audio_dac};
		bitn++;
	end
	mclk_n++;
end

// ------------------------------------------------------------------ pad presses
integer pr_f [0:7], pr_len [0:7];
reg [31:0] pr_k [0:7];
integer n_press = 0;
always @(posedge video_vs) begin
	reg [31:0] k; k = 0;
	for (int i = 0; i < n_press; i++)
		if (running && frame_no >= pr_f[i] && frame_no < pr_f[i] + pr_len[i]) k = k | pr_k[i];
	cont1_key <= k;
end

// ------------------------------------------------------------------ bridge transactions
task automatic br_write(input [31:0] a, input [31:0] d);
	@(negedge clk_74a);
	bridge_addr    = a;
	bridge_wr_data = d;
	repeat (2) @(negedge clk_74a);
	bridge_wr = 1'b1;
	@(negedge clk_74a);
	bridge_wr = 1'b0;
	repeat (wr_cycles > 4 ? wr_cycles - 4 : 0) @(negedge clk_74a);
endtask

// one read transaction: returns what the bus held 4 clocks after the address
// (the answer to the previous read strobe), then strobes this address
task automatic br_read_raw(input [31:0] a, output [31:0] prev);
	@(negedge clk_74a);
	bridge_addr = a;
	repeat (4) @(negedge clk_74a);
	prev = bridge_rd_data;
	bridge_rd = 1'b1;
	@(negedge clk_74a);
	bridge_rd = 1'b0;
	repeat (rd_gap) @(negedge clk_74a);
endtask

task automatic br_read(input [31:0] a, output [31:0] d);
	reg [31:0] junk;
	br_read_raw(a, junk);
	br_read_raw(a, d);
endtask

// ------------------------------------------------------------------ APF commands
reg     rtr_seen = 0;
integer n_target_cmds = 0;

task automatic target_poll();
	reg [31:0] t;
	br_read(32'hF8001000, t);
	if (t[31:16] == 16'h636D) begin
		n_target_cmds++;
		$display("[%0t] target command %04h", $time, t[15:0]);
		br_write(32'hF8001000, {16'h6275, t[15:0]});
		if (t[15:0] == 16'h0140) rtr_seen = 1;
		else $display("[%0t]   (only 0140 is answered with data; %04h gets result 0)", $time, t[15:0]);
		br_write(32'hF8001000, {16'h6F6B, 16'h0000});
	end
endtask

task automatic host_cmd(input [15:0] cmd, input [31:0] p0, input [31:0] p1, input [31:0] p2, output [15:0] result);
	reg [31:0] s;
	integer tries;
	br_write(32'hF8000020, p0);
	br_write(32'hF8000024, p1);
	br_write(32'hF8000028, p2);
	br_write(32'hF8000000, {16'h434D, cmd});
	tries = 0;
	do begin
		br_read(32'hF8000000, s);
		tries++;
	end while (s[31:16] != 16'h4F4B && tries < 2000);
	result = s[15:0];
	if (tries >= 2000) begin $display("[%0t] HOST ERROR: command %04h never completed (status %08h)", $time, cmd, s); errors++; end
endtask

// SDRAM layout of the Wolf controller (sdram.sv): word address w = byte address / 2,
// bank w[23:22], row w[21:9], column w[8:0] (A9 = 0)
function automatic [24:0] sd_index(input [23:0] w);
`ifdef SDRAM_MAP_LINEAR
	return {1'b0, w};
`else
	return {w[23:22], w[21:9], 1'b0, w[8:0]};
`endif
endfunction

// stream a file into a data slot: Pocket writes 32-bit big-endian words
task automatic slot_load(input [15:0] id, input [31:0] base, input [31:0] size, input string path);
	integer fd, c, i, sent;
	reg [31:0] w;
	reg [15:0] r;
	real t0;
	fd = $fopen(path, "rb");
	if (fd == 0) begin $display("HOST ERROR: cannot open %s", path); errors++; return; end
	host_cmd(16'h0082, {16'd0, id}, size, 0, r);
	$display("[%0t] 0082 data slot request write slot %0d size %0d: result %0d", $time, id, size, r);
	t0 = $realtime;
	sent = 0;
	for (i = 0; i < size; i = i + 4) begin
		w = 0;
		for (int b = 0; b < 4; b++) begin
			c = $fgetc(fd);
			w = {w[23:0], (c < 0) ? 8'h00 : c[7:0]};
		end
		if (preload && id == 16'd1 && i >= bridge_kb * 1024 && i < size - bridge_kb * 1024) begin
			// straight into the SDRAM model (the controller's layout), as if the bridge had written it
			sdr.mem[sd_index(24'((base + i) >> 1))]     = {w[23:16], w[31:24]};
			sdr.mem[sd_index(24'((base + i) >> 1) + 1)] = {w[7:0],  w[15:8]};
		end
		else begin
			br_write(base + i, w);
			sent++;
		end
		if (i % (4 * 1024 * 1024) == 0 && i != 0)
			$display("[%0t] slot %0d: %0d MB, wall %.0f s", $time, id, i >> 20, dpi_wall());
	end
	$fclose(fd);
	$display("[%0t] slot %0d loaded: %0d bytes (%0d words over the bridge) in %.2f ms simulated", $time, id, size, sent, ($realtime - t0) / 1.0e6);
endtask

// compare the SDRAM model with a file (data slot 1 landed where the board reads it?)
task automatic sdram_check(input [31:0] base, input [31:0] size, input string path);
	integer fd, c0, c1, bad, i;
	reg [15:0] want, got;
	fd = $fopen(path, "rb");
	if (fd == 0) begin $display("CHECK ERROR: cannot open %s", path); errors++; return; end
	bad = 0;
	for (i = 0; i < size; i = i + 2) begin
		c0 = $fgetc(fd); c1 = $fgetc(fd);
		want = {(c1 < 0) ? 8'h00 : c1[7:0], c0[7:0]};      // the ROM image is 16-bit little endian
		got  = sdr.mem[sd_index(24'((base + i) >> 1))];
		if (got !== want) begin
			bad++;
			if (bad <= 8) $display("  SDRAM word at byte %07h: %04h, file %04h", base + i, got, want);
		end
	end
	$fclose(fd);
	if (bad) begin $display("[%0t] SDRAM CHECK FAILED: %0d of %0d words differ from %s", $time, bad, size / 2, path); errors++; end
	else $display("[%0t] SDRAM check: all %0d words match %s", $time, size / 2, path);
endtask

// read a data slot back the way the Pocket does at Quit (0080, then buffered reads)
task automatic slot_read(input [15:0] id, input [31:0] base, input [31:0] size, input string path);
	reg [15:0] r;
	reg [31:0] d;
	integer i;
	host_cmd(16'h0080, {16'd0, id}, 0, 0, r);
	$display("[%0t] 0080 data slot request read slot %0d: result %0d", $time, id, r);
	dpi_raw_open(path);
	br_read_raw(base, d);                          // primes the buffer
	for (i = 4; i <= size; i = i + 4) begin
		br_read_raw((i < size) ? base + i : base + size - 4, d);   // returns word i-4
		for (int b = 3; b >= 0; b--) dpi_raw_byte(d[8 * b +: 8]);
	end
	dpi_raw_close();
	$display("[%0t] slot %0d: %0d bytes read back to %s", $time, id, size, path);
endtask

// ------------------------------------------------------------------ the host script
initial begin : host
	integer fd, n, a0, a1, a2, a3;
	string  line, op, path;
	reg [15:0] r;
	reg [31:0] d;
	real t;

	void'($value$plusargs("script=%s", script));
	void'($value$plusargs("outdir=%s", outdir));
	void'($value$plusargs("frames=%s", frames_list));
	void'($value$plusargs("every=%d", every));
	void'($value$plusargs("wr_cycles=%d", wr_cycles));
	void'($value$plusargs("rd_gap=%d", rd_gap));
	void'($value$plusargs("bridge_kb=%d", bridge_kb));
	void'($value$plusargs("timeout_ms=%d", timeout_ms));
	void'($value$plusargs("hb_ms=%d", hb_ms));
	preload = $test$plusargs("preload");
	if ($value$plusargs("wav=%s", wav_path)) begin dpi_wav_open(wav_path); wav_on = 1; end
	begin
		string ps;
		if ($value$plusargs("press=%s", ps)) begin
			n = $sscanf(ps, "%d:%h:%d", pr_f[0], pr_k[0], pr_len[0]);
			if (n == 3) n_press = 1;
		end
	end
	dpi_cap_setup(outdir, frames_list, every);

	fd = $fopen(script, "r");
	if (fd == 0) begin $display("no script (+script=FILE)"); $finish; end
	$display("[%0t] host script %s, write every %0d clk_74a, %s", $time, script, wr_cycles,
	         preload ? $sformatf("slot 1 preloaded except %0d KB at each end", bridge_kb) : "every word over the bridge");

	while (!$feof(fd)) begin
		line = "";
		void'($fgets(line, fd));
		if (line.len() < 2 || line[0] == "#") continue;
		op = ""; a0 = 0; a1 = 0; a2 = 0; a3 = 0; path = "";
		n = $sscanf(line, "%s", op);
		if (op == "WAIT_US") begin
			n = $sscanf(line, "%s %d", op, a0);
			#(a0 * 1000.0);
		end
		else if (op == "STATUS") begin
			// Request Status until the core reports at least the given state
			n = $sscanf(line, "%s %d", op, a0);
			do begin
				host_cmd(16'h0000, 0, 0, 0, r);
				if (r < a0) #(100000.0);
			end while (r < a0);
			$display("[%0t] 0000 status: %0d", $time, r);
		end
		else if (op == "HOSTCMD") begin
			n = $sscanf(line, "%s %h %h %h %h", op, a0, a1, a2, a3);
			host_cmd(a0[15:0], a1, a2, a3, r);
			$display("[%0t] host command %04h (%08h %08h %08h): result %04h", $time, a0[15:0], a1, a2, a3, r);
			if (a0[15:0] == 16'h0011) begin running = 1; t_reset_exit = $realtime; end
			if (a0[15:0] == 16'h0010) running = 0;
		end
		else if (op == "WRITE") begin
			n = $sscanf(line, "%s %h %h", op, a0, a1);
			br_write(a0, a1);
		end
		else if (op == "READ") begin
			n = $sscanf(line, "%s %h", op, a0);
			br_read(a0, d);
			$display("[%0t] bridge read %08h: %08h", $time, a0, d);
		end
		else if (op == "DATATABLE") begin
			// slot table entry: id, size (what the Pocket fills in for each loaded slot)
			n = $sscanf(line, "%s %d %h %h", op, a0, a1, a2);
			br_write(32'hF8002000 + a0 * 8, a1);
			br_write(32'hF8002004 + a0 * 8, a2);
		end
		else if (op == "SLOT") begin
			n = $sscanf(line, "%s %h %h %h %s", op, a0, a1, a2, path);
			slot_load(a0[15:0], a1, a2, path);
		end
		else if (op == "CHECK_SDRAM") begin
			n = $sscanf(line, "%s %h %h %s", op, a0, a1, path);
			sdram_check(a0, a1, path);
		end
		else if (op == "WAIT_RTR") begin
			n = $sscanf(line, "%s %d", op, a0);
			t = $realtime;
			while (!rtr_seen && $realtime - t < a0 * 1.0e6) begin
				target_poll();
				if (!rtr_seen) #(50000.0);
			end
			if (rtr_seen) $display("[%0t] Ready to Run (0140) received", $time);
			else begin $display("[%0t] HOST ERROR: no Ready to Run (0140) within %0d ms", $time, a0); errors++; end
		end
		else if (op == "RUN_FRAMES") begin
			n = $sscanf(line, "%s %d", op, a0);
			t = $realtime;
			while (frame_no < a0 && $realtime - t < timeout_ms * 1.0e6) begin
				#(hb_ms * 1.0e6);
				host_cmd(16'h0000, 0, 0, 0, r);         // the Pocket's heartbeat status poll
				target_poll();
				if (frame_no == 0 && $realtime - t > 200.0e6) begin
					$display("[%0t] RUN ERROR: no video frame within 200 ms of Reset Exit", $time);
					errors++;
					break;
				end
			end
			if (frame_no < a0) begin $display("[%0t] RUN ERROR: %0d of %0d frames", $time, frame_no, a0); errors++; end
		end
		else if (op == "READ_SLOT") begin
			n = $sscanf(line, "%s %h %h %h %s", op, a0, a1, a2, path);
			slot_read(a0[15:0], a1, a2, path);
		end
		else if (op == "END") break;
		else begin $display("script: unknown line: %s", line); errors++; end
	end
	$fclose(fd);
	finish_up();
end

task automatic finish_up();
	if (wav_on) dpi_wav_close();
	sdr.report();
	if (m0.errors || m1.errors) begin $display("PSRAM model errors: %0d / %0d", m0.errors, m1.errors); errors += m0.errors + m1.errors; end
	errors += sdr.total_errors;
	$display("RESULT: %0d frames after board reset (%0d with pixels), %0d errors, %.1f ms simulated, wall %.0f s",
	         frame_no, frames_good, errors, $realtime / 1.0e6, dpi_wall());
	$finish;
endtask

endmodule
