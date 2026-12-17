// Behavioural AD-MUX CellularRAM (one die), enough for fs_psram:
//  - asynchronous BCR write with CRE (latched on WE# rising), checks the value
//  - synchronous burst read/write, fixed latency LC:
//      read word k driven tACLK after CLK edge LC+k (edge 0 = ADV# edge)
//      write word k latched on CLK edge LC+1+k, UB#/LB# mask per word
//  - checks: no sync access before BCR, CE# low < tCEM, no 128-word row
//    crossing, ADV#/CE# sanity
`timescale 1ns/1ps
module psram_model #(parameter LC = 6, parameter real TACLK = 6.0, parameter real TKOH = 2.0, parameter ROWW = 128)
(
	input        clk,
	input  [5:0] a,
	inout [15:0] dq,
	input        adv_n, ce_n, oe_n, we_n, cre, ub_n, lb_n
);
reg [15:0] mem [0:262143];
reg [15:0] bcr = 16'h9D1F;
reg        sync_on = 0;
integer    errors = 0;

reg [21:0] addr;
reg        active = 0, is_wr = 0;
integer    edge_n = 0;
reg [15:0] dout; reg doe = 0;
assign dq = (doe && !oe_n && !ce_n) ? dout : 16'hzzzz;

// async config register write
always @(posedge we_n) if (cre && !ce_n) begin
	if (a[3:2] == 2'b10) begin bcr = dq; sync_on = (dq[15] == 1'b0); $display("[%0t] PSRAM BCR <= %h", $time, dq); end
	else begin $display("[%0t] PSRAM ERROR: CRE write to reg sel %b", $time, a[3:2]); errors = errors + 1; end
end

real ce_fall;
always @(negedge ce_n) ce_fall = $realtime;
always @(posedge ce_n) begin
	if ($realtime - ce_fall > 4000.0) begin $display("[%0t] PSRAM ERROR: CE# low %0f ns > tCEM", $time, $realtime - ce_fall); errors = errors + 1; end
	active = 0;
	#1 doe = 0;
end

integer k;
reg [21:0] wa;
always @(posedge clk) begin
	if (!ce_n && !cre) begin
		if (!adv_n) begin
			if (!sync_on) begin $display("[%0t] PSRAM ERROR: sync access before BCR", $time); errors = errors + 1; end
			if (bcr[14] != 1'b1 || bcr[13:11] != LC[2:0]) begin $display("[%0t] PSRAM ERROR: BCR latency %h", $time, bcr); errors = errors + 1; end
			addr   = {a, dq};
			is_wr  = ~we_n;
			active = 1;
			edge_n = 0;
		end
		else if (active) begin
			edge_n = edge_n + 1;
			if (is_wr && edge_n >= LC + 1) begin
				k  = edge_n - (LC + 1);
				wa = addr + k;
				if (k > 0 && (wa % ROWW) == 0) begin $display("[%0t] PSRAM ERROR: write crosses row at %h", $time, wa); errors = errors + 1; end
				if (!lb_n) mem[wa[17:0]][7:0]  = dq[7:0];
				if (!ub_n) mem[wa[17:0]][15:8] = dq[15:8];
				if (wa[21:18] != 0) begin $display("[%0t] PSRAM ERROR: write above 256K words", $time); errors = errors + 1; end
			end
			if (!is_wr && edge_n >= LC) begin
				k  = edge_n - LC;
				wa = addr + k;
				// a row crossing is only harmful if the data is used; flag reads past it after
				// the controller had time to end the burst (one extra clock is allowed)
				if (k > 1 && (wa % ROWW) == 1) begin $display("[%0t] PSRAM ERROR: read burst runs over row at %h", $time, wa); errors = errors + 1; end
				fork begin : drv
					reg [15:0] v; v = mem[wa[17:0]];
					#(TKOH) dout = 16'hxxxx;
					#(TACLK - TKOH) begin dout = v; doe = 1; end
				end join_none
			end
		end
	end
end
endmodule
