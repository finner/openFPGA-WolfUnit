//============================================================================
//  Behavioural stand-ins for the Intel megafunctions the Pocket top uses
//  (simulation only; Quartus supplies the real ones):
//    mf_pllbase    the core PLL: clk_sys 96 MHz, clk_vid = clk_sys / 12 with
//                  rising edges on clk_sys rising edges, clk_vid_90 three
//                  clk_sys periods (90 degrees) later; locked after LOCK_NS
//    altddio_out   DDR output register (datain_h while outclock is high,
//                  datain_l while it is low; both registered on the rising
//                  edge, datain_l re-registered on the falling edge)
//    dcfifo        dual-clock FIFO, show-ahead or normal, with the usual
//                  pointer synchroniser latency (rdempty clears a few read
//                  clocks after a write); overflow is reported
//    mf_datatable  the APF data slot table (256 x 32 dual port, registered
//                  address and output, two clocks of read latency)
//
//  The clock periods are in whole picoseconds so that clk_vid stays exactly
//  12 clk_sys periods long.
//
//  Copyright (C) 2026 - GPL-3.0-or-later
//============================================================================
`timescale 1ns/1ps

module mf_pllbase #(
	parameter real HALF_SYS = 5.208,      // clk_sys 96.006 MHz
	parameter integer VID_DIV = 12,       // clk_vid = clk_sys / 12
	parameter real LOCK_NS  = 20000.0
)
(
	input  wire refclk,
	input  wire rst,
	output reg  outclk_0 = 1'b0,
	output reg  outclk_1 = 1'b0,
	output reg  outclk_2 = 1'b0,
	output reg  outclk_3 = 1'b0,
	output reg  outclk_4 = 1'b0,
	output reg  locked   = 1'b0
);
	localparam real HALF_VID = HALF_SYS * VID_DIV;
	initial begin #(HALF_SYS * 4); forever #(HALF_SYS) outclk_0 = ~outclk_0; end
	initial begin #(HALF_SYS * 5); forever begin outclk_1 = 1'b1; #(HALF_VID); outclk_1 = 1'b0; #(HALF_VID); end end
	initial begin #(HALF_SYS * 11); forever begin outclk_2 = 1'b1; #(HALF_VID); outclk_2 = 1'b0; #(HALF_VID); end end
	initial #(LOCK_NS) locked = 1'b1;
endmodule

module altddio_out #(
	parameter extend_oe_disable = "OFF",
	parameter intended_device_family = "Cyclone V",
	parameter invert_output = "OFF",
	parameter lpm_hint = "UNUSED",
	parameter lpm_type = "altddio_out",
	parameter oe_reg = "UNREGISTERED",
	parameter power_up_high = "OFF",
	parameter integer width = 1
)
(
	input  [width-1:0] datain_h,
	input  [width-1:0] datain_l,
	input              outclock,
	output [width-1:0] dataout,
	input              aclr, aset, oe, outclocken, sclr, sset,
	output             oe_out
);
	reg [width-1:0] rh = '0, rl = '0, rl_n = '0;
	always @(posedge outclock) begin rh <= datain_h; rl <= datain_l; end
	always @(negedge outclock) rl_n <= rl;
	assign dataout = outclock ? rh : rl_n;
	assign oe_out = 1'b1;
endmodule

module dcfifo #(
	parameter intended_device_family = "Cyclone V",
	parameter integer lpm_numwords = 16,
	parameter integer lpm_widthu = 4,
	parameter integer lpm_width = 8,
	parameter lpm_showahead = "ON",
	parameter lpm_type = "dcfifo",
	parameter overflow_checking = "ON",
	parameter underflow_checking = "ON",
	parameter integer rdsync_delaypipe = 4,
	parameter integer wrsync_delaypipe = 4,
	parameter use_eab = "ON",
	parameter add_usedw_msb_bit = "OFF",
	parameter write_aclr_synch = "OFF",
	parameter read_aclr_synch = "OFF"
)
(
	input                     wrclk,
	input                     wrreq,
	input     [lpm_width-1:0] data,
	input                     rdclk,
	input                     rdreq,
	output    [lpm_width-1:0] q,
	output                    rdempty,
	input                     aclr,
	output                    wrfull, rdfull, wrempty,
	output   [lpm_widthu-1:0] rdusedw, wrusedw,
	input                     eccstatus
);
	localparam integer N = lpm_numwords;
	reg [lpm_width-1:0] mem [0:N-1];
	integer wp = 0, rp = 0;          // free-running counts
	integer wp_s [0:7];              // write pointer as the read side sees it
	integer rp_s [0:7];
	integer overflows = 0;
	reg [lpm_width-1:0] q_r = '0;
	integer i;
	initial for (i = 0; i < 8; i++) begin wp_s[i] = 0; rp_s[i] = 0; end

	always @(posedge wrclk) begin
		if (wrreq) begin
			if (wp - rp_s[wrsync_delaypipe - 1] >= N) begin
				overflows = overflows + 1;
				if (overflows <= 5) $display("[%0t] DCFIFO %m ERROR: write while full (word dropped)", $time);
			end
			else begin
				mem[wp % N] <= data;
				wp <= wp + 1;
			end
		end
		rp_s[0] <= rp;
		for (i = 1; i < 8; i++) rp_s[i] <= rp_s[i - 1];
	end

	always @(posedge rdclk) begin
		wp_s[0] <= wp;
		for (i = 1; i < 8; i++) wp_s[i] <= wp_s[i - 1];
		if (rdreq && rp != wp_s[rdsync_delaypipe - 1]) begin
			rp <= rp + 1;
			if (lpm_showahead != "ON") q_r <= mem[rp % N];
		end
	end
	assign rdempty = (rp == wp_s[rdsync_delaypipe - 1]);
	assign q       = (lpm_showahead == "ON") ? mem[rp % N] : q_r;
	assign wrfull  = (wp - rp_s[wrsync_delaypipe - 1]) >= N;
	assign rdfull  = (wp_s[rdsync_delaypipe - 1] - rp) >= N;
	assign wrempty = (wp == rp_s[wrsync_delaypipe - 1]);
	assign rdusedw = lpm_widthu'(wp_s[rdsync_delaypipe - 1] - rp);
	assign wrusedw = lpm_widthu'(wp - rp_s[wrsync_delaypipe - 1]);
endmodule

module mf_datatable (
	input  [7:0]  address_a,
	input  [7:0]  address_b,
	input         clock_a,
	input         clock_b,
	input  [31:0] data_a,
	input  [31:0] data_b,
	input         wren_a,
	input         wren_b,
	output reg [31:0] q_a,
	output reg [31:0] q_b
);
	reg [31:0] mem [0:255];
	reg [31:0] qa_r, qb_r;
	integer i;
	initial for (i = 0; i < 256; i++) mem[i] = 32'd0;
	always @(posedge clock_a) begin
		if (wren_a) mem[address_a] <= data_a;
		qa_r <= wren_a ? data_a : mem[address_a];
		q_a  <= qa_r;
	end
	always @(posedge clock_b) begin
		if (wren_b) mem[address_b] <= data_b;
		qb_r <= wren_b ? data_b : mem[address_b];
		q_b  <= qb_r;
	end
endmodule
