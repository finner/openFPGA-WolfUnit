//============================================================================
//  ADSP-2105 digital signal processor
//
//  The Analog Devices ADSP-2105 as the Midway DCS sound board uses it. The
//  instruction set follows MAME's core (devices/cpu/adsp2100: adsp2100.cpp,
//  2100ops.hxx) exactly, including its arithmetic quirks (MAC products are
//  formed in 32 bits, MAC rounding looks at the product's low half, MR2 is
//  kept as a 16-bit field), because MAME is what the games are checked
//  against. The chip's control registers, timer and SPORT1 autobuffering
//  follow MAME's DCS driver (mame/shared/dcs.cpp), which emulates them for
//  the CPU core (so SPORT1 behaves as MAME's DCS boards make it). The board
//  itself stays outside: its module decodes the external spaces and the
//  boot memory.
//
//  Execution model
//  ---------------
//  A multi-cycle state machine on clk_sys (96 MHz). The real chip runs one
//  instruction per cycle at 10 MHz, as MAME counts it. `tick` gives one
//  pulse per 10 MHz cycle and each pulse is a token; an instruction needs a
//  token to start. When memory is slow (the board's ROM is in SDRAM) tokens
//  pile up and the following instructions run back to back until the core
//  has caught up, so on average the program runs at exactly 10 MIPS and
//  keeps MAME's timing. Up to 8191 tokens are kept (819 us). The most the
//  DCS programs owe is about 2700, just after a boot: MAME loads a boot page
//  in no time, here it takes up to 200 us, and the new program starts by
//  copying code out of the sound ROM.
//
//  An instruction takes 5 clocks without memory (fetch, opcode, decode,
//  execute, write back), 7 with a memory access and 9 with two in internal
//  memory; external memory adds the board's latency. The S_TOP clock reads
//  internal program memory, so such a fetch needs no clock of its own.
//    S_TOP   instruction boundary: SPORT1 half-buffer moves, interrupts,
//            start of the fetch
//    S_OPW   opcode arrives; next PC and the DO-loop end check; the
//            instruction's class decoded
//    S_DEC   decode: condition, operands, the DAG registers it modifies,
//            the shift code, memory plan
//    S_EX1   execute: ALU, MAC product, shifter, DAG post-modify, and the
//            write back's plan (which registers take which result); then
//            the memory accesses, if any (they never feed the execute)
//    S_ACC   memory access issued
//    S_ACCW  memory access done
//    S_EX2   write back: MAC accumulate, registers, flags, stacks, PC
//  Each state works from what the one before registered, so no state has
//  more than one step's logic (timing at 96 MHz): the write back only
//  routes results to the registers its plan names, in the bank its plan
//  names, and the decode reads the data registers through copies of the
//  bank bit made a clock before (MSTAT never changes in the two clocks
//  before a decode).
//
//  Memory
//  ------
//  Inside the chip (mode MMAP = 0): program RAM 0000-03FF (1K x 24, loaded
//  by the boot), data RAM 3800-39FF (512 x 16), control registers
//  3FE0-3FFF. Everything else goes to the external port: ext_req (one
//  clock) with ext_pm (program or data space), ext_we, ext_addr, ext_wdata;
//  the board answers with ext_ack (one clock) and ext_rdata (24 bits for
//  program memory, data space words in [15:0]).
//
//  Boot: after reset, and when the program writes the system control
//  register with bit 9 set, the chip resets and loads its program RAM from
//  the 8-bit boot memory (boot_req / boot_addr / boot_ack / boot_data, byte
//  addresses within the page; the board picks the page). Byte 3 gives the
//  length, (n + 1) x 8 words of 4 bytes with the opcode in bytes 0-2 (MAME
//  load_boot_data). Registers keep their values over a reset, as in MAME.
//
//  Control registers (MAME dcs.cpp adsp_control_r/w): writes are stored and
//  read back, except
//    3FE5  program flags (MAME's toggling bits 1-2)
//    3FEF  SPORT1 autobuffer: bit 1 off stops transmission
//    3FF1  SPORT1 SCLK divider, 3FF2 SPORT1 control (bit 14 internal clock)
//    3FFB-3FFD  timer scale, count, period (count reads the live value;
//               the timer counts instruction cycles)
//    3FFF  system control: bit 9 reboots (and reads back 0), bit 11 off
//          stops SPORT1
//
//  SPORT1 transmit with autobuffering is the DCS's DAC output, done the way
//  MAME's DCS driver does it (dcs.cpp sound_tx_callback, dcs_irq) so the
//  program sees exactly what it sees there. Writing TX1 while SPORT1 and
//  its autobuffer are on starts it (the word written is not sent): the
//  autobuffer's I register (AUTOBUF bits 11-9; M = {I bit 2, bits 8-7},
//  L = the same number as I) is rounded down to a multiple of 16, and from
//  then on every half buffer (L / 2M words of 32 x (SCLKDIV + 1) cycles
//  with the internal clock, else 320 cycles, MAME's 31250 Hz external clock)
//  the words from I on are moved to a FIFO in one go, I steps past them, and
//  at the end of the buffer I goes back to its base and the SPORT1 transmit
//  interrupt is raised. These moments count instruction cycles, as MAME's
//  timer does, so they fall between the same two instructions as there.
//  The FIFO feeds the DAC on the tick, one word per word period
//  (sport1_data, one-clock sport1_strobe), starting 16 words after the first
//  half buffer so the token debt never starves it. Up to 448 words a block.
//
//  Interrupts (ADSP-2101 family priority): IRQ2 (vector 04, IMASK bit 5),
//  IRQ1 / SPORT1 transmit (10, bit 2), IRQ0 / SPORT1 receive (14, bit 1),
//  timer (18, bit 0). ICNTL bits 0-2 make IRQ0-2 edge (latched) or level
//  sensitive, ICNTL bit 4 allows nesting. They are checked before every
//  instruction (MAME at each time slice and after RTI or IMASK writes).
//
//  IDLE does nothing: MAME only ends its time slice there and carries on
//  with the next instruction.
//
//  Copyright (C) 2026 Gm0rk - GPL-3.0-or-later
//============================================================================

module adsp2105
(
	input             clk,           // 96 MHz
	input             reset,         // held: chip in reset; released: boot, then run
	input             dac_reset,     // clears the DAC FIFO (system reset; a chip reset
	                                 // lets it play out, as MAME's DAC buffer does)
	input             tick,          // one clock per instruction cycle (10 MHz)

	// external program / data memory
	output reg        ext_req,       // one clock: start an access
	output reg        ext_pm,        // 1 program space, 0 data space
	output reg        ext_we,
	output reg [13:0] ext_addr,
	output reg [23:0] ext_wdata,     // program word, or data word in [15:0]
	input             ext_ack,       // one clock: done (ext_rdata valid for reads)
	input      [23:0] ext_rdata,

	// boot memory (8 bits, byte address within the boot page)
	output reg        boot_req,      // one clock
	output reg [11:0] boot_addr,
	input             boot_ack,      // one clock: boot_data valid
	input       [7:0] boot_data,
	output reg        booting,       // a boot load is running

	// interrupt pins
	input             irq2,          // level
	input             irq1,          // level (SPORT1 transmit shares its vector)
	input             irq0,          // level

	// SPORT1 transmit (DAC)
	output reg [15:0] sport1_data,   // the word last sent
	output reg        sport1_strobe, // one clock per word sent
	output reg        sport1_on,     // transmitting

	// debug
	output reg [13:0] dbg_pc,        // address of the instruction decoded
	output reg [23:0] dbg_op,
	output reg        dbg_retire,    // one clock per instruction (at decode)
	output reg        dbg_irq        // one clock per interrupt taken
);

//----------------------------------------------------------------------------
// Constants
//----------------------------------------------------------------------------

// data register file slots (per bank): group-0 codes 0-15, then AF, MF, SB
localparam [4:0] R_AX0 = 5'd0,  R_AX1 = 5'd1,  R_MX0 = 5'd2,  R_MX1 = 5'd3,
                 R_AY0 = 5'd4,  R_AY1 = 5'd5,  R_MY0 = 5'd6,  R_MY1 = 5'd7,
                 R_SI  = 5'd8,  R_SE  = 5'd9,  R_AR  = 5'd10, R_MR0 = 5'd11,
                 R_MR1 = 5'd12, R_MR2 = 5'd13, R_SR0 = 5'd14, R_SR1 = 5'd15,
                 R_AF  = 5'd16, R_MF  = 5'd17, R_SB  = 5'd18;

// ASTAT bits
localparam AZ = 0, AN = 1, AV = 2, AC = 3, AS = 4, AQ = 5, MV = 6, SS = 7;
// MSTAT bits
localparam M_BANK = 0, M_REV = 1, M_STICKY = 2, M_SAT = 3, M_INT = 4, M_TIMER = 5, M_GO = 6;
// SSTAT bits
localparam PC_EMPTY = 0, PC_OVER = 1, CNT_EMPTY = 2, CNT_OVER = 3,
           STAT_EMPTY = 4, STAT_OVER = 5, LOOP_EMPTY = 6, LOOP_OVER = 7;

// control registers (index from 3FE0)
localparam [4:0] C_PFDATA = 5'd5, C_PFCTL = 5'd6, C_S1AUTO = 5'd15, C_S1SCLK = 5'd17,
                 C_S1CTL = 5'd18, C_TSCALE = 5'd27, C_TCOUNT = 5'd28, C_TPERIOD = 5'd29,
                 C_SYSCTL = 5'd31;

// states
localparam [3:0] S_RESET = 4'd0,  S_BOOTLEN = 4'd1, S_BOOTW = 4'd2, S_TOP  = 4'd3,
                 S_OPW   = 4'd4,  S_DEC     = 4'd5, S_ACC   = 4'd6, S_ACCW = 4'd7,
                 S_EX1   = 4'd8,  S_EX2     = 4'd9;

// access kinds (what S_ACCW does with the result)
localparam [1:0] K_M1 = 2'd0, K_M2 = 2'd1, K_DMA = 2'd2;

// where a register move's value comes from (the write back's plan)
localparam [2:0] MV_O   = 3'd0,          // o_mv, read at decode
                 MV_SRL = 3'd1,          // SR0 / SR1 after the shift
                 MV_SRH = 3'd2,
                 MV_XSE = 3'd3,          // SE after the shift
                 MV_M1H = 3'd4,          // memory word: program memory's upper 16 bits
                 MV_M1L = 3'd5,          //   data memory
                 MV_IMM = 3'd6;          // immediate

//----------------------------------------------------------------------------
// Helper functions (MAME 2100ops.hxx)
//----------------------------------------------------------------------------

function automatic [15:0] sext8(input [15:0] v);
	sext8 = {{8{v[7]}}, v[7:0]};
endfunction

function automatic [15:0] sext14(input [15:0] v);
	sext14 = {{2{v[13]}}, v[13:0]};
endfunction

// circular buffer base mask for a length (MAME m_mask_table)
function automatic [13:0] lmask(input [13:0] l);
	if      (l > 14'h2000) lmask = 14'h0000;
	else if (l > 14'h1000) lmask = 14'h2000;
	else if (l > 14'h0800) lmask = 14'h3000;
	else if (l > 14'h0400) lmask = 14'h3800;
	else if (l > 14'h0200) lmask = 14'h3c00;
	else if (l > 14'h0100) lmask = 14'h3e00;
	else if (l > 14'h0080) lmask = 14'h3f00;
	else if (l > 14'h0040) lmask = 14'h3f80;
	else if (l > 14'h0020) lmask = 14'h3fc0;
	else if (l > 14'h0010) lmask = 14'h3fe0;
	else if (l > 14'h0008) lmask = 14'h3ff0;
	else if (l > 14'h0004) lmask = 14'h3ff8;
	else if (l > 14'h0002) lmask = 14'h3ffc;
	else if (l > 14'h0001) lmask = 14'h3ffe;
	else                   lmask = 14'h3fff;
endfunction

// post-modify with circular wrap (MAME modify_address): {wrapped up, new I}
function automatic [14:0] circ(input [13:0] i, input [13:0] m, input [13:0] b, input [13:0] l);
	reg [13:0] n;
	reg [14:0] top;
	begin
		n   = i + m;
		top = {1'b0, b} + {1'b0, l};
		if (n < b)                 circ = {1'b0, n + l};
		else if ({1'b0, n} >= top) circ = {1'b1, n - l};
		else                       circ = {1'b0, n};
	end
endfunction

function automatic [13:0] rev14(input [13:0] v);
	integer k;
	for (k = 0; k < 14; k = k + 1)
		rev14[k] = v[13 - k];
endfunction

// leading zeros of a 16-bit value (16 for zero)
function automatic [4:0] lz16(input [15:0] v);
	integer k;
	reg     found;
	begin
		lz16  = 5'd16;
		found = 1'b0;
		for (k = 15; k >= 0; k = k - 1)
			if (!found && v[k]) begin
				lz16  = 5'd15 - k[4:0];
				found = 1'b1;
			end
	end
endfunction

// condition codes other than 14 (NOT CE, which counts the counter down)
function automatic cond_flags(input [3:0] c, input [7:0] s);
	case (c)
		4'd0:  cond_flags = s[AZ];
		4'd1:  cond_flags = !s[AZ];
		4'd2:  cond_flags = !((s[AN] ^ s[AV]) | s[AZ]);
		4'd3:  cond_flags = (s[AN] ^ s[AV]) | s[AZ];
		4'd4:  cond_flags = s[AN] ^ s[AV];
		4'd5:  cond_flags = !(s[AN] ^ s[AV]);
		4'd6:  cond_flags = s[AV];
		4'd7:  cond_flags = !s[AV];
		4'd8:  cond_flags = s[AC];
		4'd9:  cond_flags = !s[AC];
		4'd10: cond_flags = s[AS];
		4'd11: cond_flags = !s[AS];
		4'd12: cond_flags = s[MV];
		4'd13: cond_flags = !s[MV];
		default: cond_flags = 1'b1;
	endcase
endfunction

// ALU (MAME alu_op_ar / alu_op_af): {flags, result}. One 17-bit adder
// a + b + cin serves every arithmetic op (subtraction as a + ~b + 1, so its
// carry out is MAME's !borrow); the overflow uses MAME's operands (x + (y +
// carry) for ADD with carry looks at the sum y + carry)
function automatic [23:0] alu(input [3:0] f, input [15:0] x, input [15:0] y, input [7:0] s_in, input sticky);
	reg [16:0] r;
	reg [15:0] a, b, lg;
	reg        ci, b15;
	reg  [7:0] s;
	begin
		s = s_in;
		// CLR_FLAGS: C, N, Z, and V unless sticky
		s[AC] = 1'b0; s[AN] = 1'b0; s[AZ] = 1'b0;
		if (!sticky) s[AV] = 1'b0;
		case (f)
			4'h0:    begin a = y;      b = 16'h0000; ci = 1'b0;      end   // Y
			4'h1:    begin a = y;      b = 16'h0000; ci = 1'b1;      end   // Y + 1
			4'h2:    begin a = x;      b = y;        ci = s_in[AC];  end   // X + Y + C
			4'h3:    begin a = x;      b = y;        ci = 1'b0;      end   // X + Y
			4'h5:    begin a = 16'h0000; b = ~y;     ci = 1'b1;      end   // -Y
			4'h6:    begin a = x;      b = ~y;       ci = s_in[AC];  end   // X - Y + C - 1
			4'h7:    begin a = x;      b = ~y;       ci = 1'b1;      end   // X - Y
			4'h8:    begin a = y;      b = 16'hFFFF; ci = 1'b0;      end   // Y - 1
			4'h9:    begin a = y;      b = ~x;       ci = 1'b1;      end   // Y - X
			4'hA:    begin a = y;      b = ~x;       ci = s_in[AC];  end   // Y - X + C - 1
			4'hF:    begin a = 16'h0000; b = x[15] ? ~x : x; ci = x[15]; end // ABS
			default: begin a = 16'h0000; b = 16'h0000; ci = 1'b0;    end
		endcase
		r = {1'b0, a} + {1'b0, b} + {16'd0, ci};
		// overflow's second operand bit: for X + Y + C MAME's y + carry
		b15 = (f == 4'h2) ? (y[15] ^ (s_in[AC] & (y[14:0] == 15'h7fff))) : b[15];
		case (f)
			4'h4:    lg = ~y;
			4'hB:    lg = ~x;
			4'hC:    lg = x & y;
			4'hD:    lg = x | y;
			default: lg = x ^ y;
		endcase
		if (f == 4'h4 || (f[3:2] == 2'b11 && f != 4'hF) || f == 4'hB)
			r = {1'b0, lg};
		case (f)
			4'h1: begin
				if (y == 16'h7fff) s[AV] = 1'b1;
				else if (y == 16'hffff) s[AC] = 1'b1;
			end
			4'h2, 4'h3, 4'h6, 4'h7, 4'h9, 4'hA: begin
				s[AV] = s[AV] | (a[15] ^ b15 ^ r[15] ^ r[16]);
				s[AC] = r[16];
			end
			4'h5: begin
				if (y == 16'h8000) s[AV] = 1'b1;
				if (y == 16'h0000) s[AC] = 1'b1;
			end
			4'h8: begin
				if (y == 16'h8000) s[AV] = 1'b1;
				else if (y == 16'h0000) s[AC] = 1'b1;
			end
			default: ;
		endcase
		if (f == 4'hF) begin
			s[AS] = x[15];
			s[AZ] = (x == 16'h0000);
			if (x == 16'h8000) begin
				s[AN] = 1'b1;
				s[AV] = 1'b1;
			end
		end
		else begin
			s[AN] = r[15];
			s[AZ] = (r[15:0] == 16'h0000);
		end
		alu = {s, r[15:0]};
	end
endfunction

// MAC operand signedness (MAME mac_op_*): RND forms and SS signed x signed;
// SU, US, UU per op
function automatic mac_xs(input [3:0] f);
	mac_xs = (f[3:2] == 2'b00) ? 1'b1 : !f[1];
endfunction

function automatic mac_ys(input [3:0] f);
	mac_ys = (f[3:2] == 2'b00) ? 1'b1 : !f[0];
endfunction

// MAC product (MAME mac_op_*): the product formed in 32 bits, shifted left
// once in fractional mode (the reference: the core forms it from mac_x and
// mac_y, see x_mul)
function automatic [31:0] mac_prod(input [3:0] f, input [15:0] x, input [15:0] y, input integer_mode);
	reg        xs, ys;
	reg [33:0] p;
	begin
		// signedness: RND forms and SS signed x signed; SU, US, UU per op
		xs = (f[3:2] == 2'b00) ? 1'b1 : !f[1];
		ys = (f[3:2] == 2'b00) ? 1'b1 : !f[0];
		p = $signed({xs & x[15], x}) * $signed({ys & y[15], y});
		mac_prod = integer_mode ? p[31:0] : {p[30:0], 1'b0};
	end
endfunction

//----------------------------------------------------------------------------
// State
//----------------------------------------------------------------------------

reg   [3:0] st;
reg  [12:0] tok;                // instruction cycles owed (see the header)

// data registers, two banks of 32 slots (MSTAT bit 0 selects)
reg  [15:0] rf [0:63];
reg   [6:0] mstat;

// MSTAT's bank bit a clock late, for the decode's reads (one copy per group
// of them, kept apart), and the bank the write back uses (set at execute)
(* preserve *) reg bk_a;        // ALU operands
(* preserve *) reg bk_m;        // MAC operands
(* preserve *) reg bk_s;        // shifter operands
(* preserve *) reg bk_v;        // moves and memory writes
(* preserve *) reg wbk;
always @(posedge clk) {bk_a, bk_m, bk_s, bk_v} <= {4{mstat[M_BANK]}};

// DAG registers
reg  [13:0] ir [0:7];
reg  [13:0] mr [0:7];           // M registers (14 bits, read sign-extended)
reg  [13:0] lr [0:7];
reg  [13:0] br [0:7];           // circular buffer bases (set when I or L is written)
reg  [13:0] lm [0:7];           // lmask(L), kept with L
integer kl;
initial for (kl = 0; kl < 8; kl = kl + 1) begin
	lr[kl] = 14'd0;                 // the power-up value
	lm[kl] = 14'h3fff;              // lmask(0)
end

// The DAG registers are read through one port per file (I, L, B, lmask(L)
// at dx_n, M at dx_m), which each state points where it needs (see "DAG
// register reads" below).
reg   [2:0] dx_n, dx_m;
reg   [2:0] dx_q, dxm_q;          // their place in S_DEC / S_EX1, set a clock before
wire [13:0] dag_i = ir[dx_n];
wire [13:0] dag_m = mr[dx_m];
wire [13:0] dag_l = lr[dx_n];
wire [13:0] dag_b = br[dx_n];
wire [13:0] dag_lm = lm[dx_n];

reg   [7:0] px;
reg  [13:0] cntr;
reg   [7:0] astat;
reg   [7:0] sstat;
reg   [5:0] imask;
reg   [4:0] icntl;

// sequencer
reg  [13:0] pc;
reg  [13:0] ppc;
reg         loop_on;            // a DO loop is active
reg  [13:0] loop_end;
reg   [3:0] loop_cond;
reg  [13:0] pcs [0:15];         // PC stack
reg   [4:0] pc_sp;
reg  [13:0] cnts [0:3];         // counter stack
reg   [2:0] cnt_sp;
reg  [17:0] loops [0:3];        // loop stack {end, condition}
reg   [2:0] loop_sp;
reg  [20:0] stats [0:3];        // status stack {mstat, imask, astat}
reg   [2:0] stat_sp;
reg         reboot;             // system control bit 9 written
reg   [2:0] flags_out;          // FL0-FL2 / FLAG OUT (no pins used)
reg         flag_out;

// interrupts
reg         lat0, lat1, lat2, latt;      // latched requests (IRQ0, IRQ1, IRQ2, timer)
reg         pin0_d, pin1_d, pin2_d;      // pin levels last clock (edge detect)
reg         s1tx_pulse;                  // SPORT1 transmit wrap, seen as a level once

// internal memories and control registers
reg  [23:0] pm_int [0:1023];
reg  [15:0] dm_int [0:511];
// control registers: the words in a small RAM (read back by the program),
// with copies of the fields the chip uses, and a bit per word that says it
// was written since reset (else it reads 0)
reg  [15:0] creg [0:31];
reg  [15:0] creg_q;                      // RAM word at a_addr (registered read)
reg  [31:0] creg_ok;                     // written since reset
reg         creg_wen;                    // write (S_ACC; the RAM takes creg_wv)
reg  [15:0] creg_wv;
reg  [15:0] c_pfctl, c_s1sclk, c_tperiod;
reg   [7:0] c_tscale;
reg   [5:0] c_s1auto;                    // S1AUTO bits 11-7, 1 ({bits 11-7, bit 1})
reg         c_s1int, c_s1on;             // S1CTL bit 14, SYSCTL bit 11
reg  [23:0] pm_q;                        // registered reads (S_TOP: at pc, else at a_addr)
reg  [15:0] dm_q;
reg   [1:0] progflags;
reg         pmw_en, dmw_en;              // internal RAM writes, done the next clock
reg   [9:0] pmw_addr;
reg   [8:0] dmw_addr;
reg  [23:0] pmw_data;
reg  [15:0] dmw_data;
reg         f_int;                       // the fetch is from internal program RAM

// timer
reg   [7:0] tscale_cnt;
reg  [15:0] tcount;

// SPORT1 autobuffer (MAME dcs.cpp: m_ireg, m_incs, m_size, the half-buffer timer)
reg         ab_on;                       // the half-buffer timer runs
reg   [2:0] ab_ireg;
reg  [13:0] ab_incs, ab_size;
reg  [21:0] ab_per;                      // word period (cycles)
reg  [21:0] ab_pcnt;                     // instruction cycles into the word period
reg  [13:0] ab_wcnt;                     // word periods into the half buffer
reg  [13:0] ab_count;                    // words per half buffer: size / (2 incs)
reg         ab_due;                      // a half buffer is due at the next boundary
reg         ab_blk;                      // moving it
reg  [14:0] ab_reg;                      // MAME's reg while moving
reg  [14:0] ab_end;                      // the buffer's end, base + size: a clock late (the
                                         // instruction that changes them is over by then;
                                         // worked out while the DAG ports read at ab_ireg)
reg  [13:0] ab_left;
reg         dv_busy;                     // count = size / (2 incs), one bit a clock
reg   [3:0] dv_n;
reg  [14:0] dv_r;
reg  [13:0] dv_q;
// DAC FIFO, read on the tick
reg  [15:0] ab_fifo [0:511];
reg   [8:0] ab_wr, ab_rd;
reg  [15:0] ab_q;
reg         fw_en;
reg   [8:0] fw_addr;
reg  [15:0] fw_data;
reg  [21:0] o_cnt;                       // ticks into the word period
reg         o_run;                       // sending
reg   [4:0] o_wait;                      // word periods before the first word
reg         o_armed;                     // the first half buffer is in

// boot
reg   [9:0] boot_last;                   // last word to load
reg   [9:0] boot_i;
reg   [1:0] boot_j;
reg  [15:0] boot_acc;

// access unit
reg         a_pm, a_we;
reg  [13:0] a_addr;
reg  [23:0] a_wdata;
reg   [1:0] a_kind;
wire        a_int_pm = a_pm && (a_addr[13:10] == 4'd0);
wire        a_int_dm = !a_pm && (a_addr[13:9] == 5'b11100);
wire        a_ctl    = !a_pm && (a_addr[13:5] == 9'h1FF);
wire        a_ext    = !(a_int_pm || a_int_dm || a_ctl);

// current instruction
reg  [23:0] op;
wire  [7:0] opc = op[23:16];
reg         cok;                         // its condition holds

// memory plan
reg         m1_on, m1_pm, m1_we, m2_on;
reg  [13:0] m1_addr, m2_addr;
reg  [23:0] m1_wdata;
reg  [23:0] m1_q, m2_q;

// DAG post-modify: the registers it works from (at decode; 1: the memory
// access's DAG, or MODIFY's; 2: a dual read's program memory DAG), the
// results (at execute), written back at the end
reg  [13:0] g1_i, g1_m, g1_b, g1_l;
reg         d1_on, d2_on;
reg   [2:0] d1_i, d2_i;
reg  [13:0] d1_v, d2_v;

// operands latched at decode
reg  [15:0] o_x, o_y;                       // ALU / MAC x and y, shifter x
reg  [15:0] o_mv;                           // register value for moves and memory writes
reg  [47:0] o_mr;                           // MR as {MR2, MR1, MR0}
reg  [31:0] o_sr;                           // SR as {SR1, SR0}
reg  [15:0] o_se, o_sb, o_af, o_ay0;
reg   [9:0] o_sd;                           // the shift taken apart (sh_dec)

// execute results
reg  [15:0] x_alu;
reg   [7:0] x_ast;                       // ASTAT after the ALU / shifter / divide
reg  [31:0] x_prod;
reg  [16:0] mac_x, mac_y;                // multiplier operands, set at decode: {sign, x}, {sign, y}
reg  [15:0] ox_v, oy_v;                  // the operands as the decode reads them
reg  [31:0] x_sr;
reg  [15:0] x_se, x_sb;
reg  [15:0] x_af, x_ay0;                 // DIVS / DIVQ

// the write back's plan (made at execute)
reg  [18:0] w_a;                         // data registers taking an ALU / MAC / shifter / divide result
reg  [18:0] w_m;                         //   the move's value
reg   [7:0] w_d;                         //   a dual read's memory word (AX0-MY1)
reg         w_afdiv;                     // AF from DIVS / DIVQ (else the ALU)
reg         w_sat;                       // MR from SAT MR (else the MAC)
reg         w_mr2s;                      // MR2 from a move to MR1 (its sign; else MR2's sign extension)
reg         w_ast_x, w_ast_mv;           // ASTAT from x_ast; MV from the accumulate
reg         w_msub, w_mrnd, w_mzb;       // accumulate: subtract, round, from zero
reg         mv_on;                       // a register move (MAME write_reg)
reg   [1:0] mv_g;                        //   its group and code
reg   [3:0] mv_c;
reg   [2:0] mv_src;                      //   its value (MV_*)
reg  [15:0] mv_imm;
reg  [13:0] mv_lm, mv_ir;                //   lmask(L) and I of the DAG register it names
reg  [18:0] pa, pm;                      // (the plan as it is made)
reg   [7:0] pd;
reg         p_mvon;
reg   [1:0] p_g;
reg   [3:0] p_c;
reg   [2:0] p_src;

//----------------------------------------------------------------------------
// Instruction classes (MAME execute_run switch on op[23:16]), decoded as the
// opcode comes in
//----------------------------------------------------------------------------

function automatic [7:0] classes(input [23:0] o);
	reg [7:0] c;
	reg       cond_am, move_am, mem_am, dual;
	begin
		c       = o[23:16];
		cond_am = (c[7:3] == 5'b00100);                      // 20-27 conditional ALU/MAC
		move_am = (c[7:3] == 5'b00101);                      // 28-2F with register move
		mem_am  = (c[7:6] == 2'b01) && (c[5:4] != 2'b00);    // 50-7F with memory
		dual    = (c[7:6] == 2'b11);                         // C0-FF dual read
		classes = {cond_am, move_am, dual,
		           cond_am | move_am | mem_am | dual,        // ALU / MAC
		           dual ? 1'b0 : o[18],                      // result to AF / MF
		           (c >= 8'h0E) && (c <= 8'h13),             // shift
		           (c == 8'h0F),                             // shift immediate
		           // conditional (condition in op[3:0])
		           (c == 8'h02 && !o[15]) || c == 8'h0A || c == 8'h0B || c == 8'h0E ||
		           (c[7:3] == 5'b00011) || cond_am};
	end
endfunction

reg  [7:0] cls;
wire c_cond_am  = cls[7];
wire c_move_am  = cls[6];
wire c_dual     = cls[5];
wire c_am       = cls[4];
// result {MR, AR, MF, AF} from op[18:17] (dual read: op[17], MR or AR)
wire am_alu     = op[17];
wire am_f       = cls[3];
wire c_shift    = cls[2];
wire c_shimm    = cls[1];
wire c_has_cond = cls[0];

//----------------------------------------------------------------------------
// Interrupt selection (MAME adsp2101 check_irqs)
//----------------------------------------------------------------------------

wire p2 = icntl[2] ? lat2 : irq2;
wire p1 = icntl[1] ? lat1 : (irq1 | s1tx_pulse);
wire p0 = icntl[0] ? lat0 : irq0;
wire take2 = p2   & imask[5];
wire take1 = p1   & imask[2];
wire take0 = p0   & imask[1];
wire taket = latt & imask[0];
wire irq_any = take2 | take1 | take0 | taket;

// SPORT1 word period in instruction cycles
wire [16:0] s1_div    = {1'b0, c_s1sclk} + 17'd1;
wire [21:0] s1_period = c_s1int ? {s1_div, 5'd0} : 22'd320;

// autobuffer registers
wire  [2:0] ab_i = c_s1auto[5:3];
wire  [2:0] ab_m = {ab_i[2], c_s1auto[2:1]};
wire  [8:0] ab_lvl = ab_wr - ab_rd;

//----------------------------------------------------------------------------
// Register access helpers
//----------------------------------------------------------------------------

// MAME read_reg0-3 (no side effects; TOPPCSTACK's pop is done by the caller;
// decode only). The DAG register (I, M, L of {g[1], c[1:0]}) comes from the
// DAG ports, which the decode points there for these reads
function automatic [15:0] rd_grp(input [1:0] g, input [3:0] c, input [13:0] di, input [13:0] dm, input [13:0] dl);
	case (g)
		2'd0: rd_grp = rf[{bk_v, 1'b0, c}];
		2'd1, 2'd2: case (c[3:2])
			2'd0:    rd_grp = {2'b00, di};
			2'd1:    rd_grp = {{2{dm[13]}}, dm};
			default: rd_grp = {2'b00, dl};                      // L, and codes 12-15 read L too
		endcase
		default: case (c)
			4'h0: rd_grp = {8'h00, astat};
			4'h1: rd_grp = {9'h000, mstat};
			4'h2: rd_grp = {8'h00, sstat};
			4'h3: rd_grp = {10'h000, imask};
			4'h4: rd_grp = {11'h000, icntl};
			4'h5: rd_grp = {2'b00, cntr};
			4'h6: rd_grp = rf[{bk_v, R_SB}];
			4'h7: rd_grp = {8'h00, px};
			4'hF: rd_grp = {2'b00, (pc_sp != 5'd0) ? pcs[pc_sp[3:0] - 4'd1] : pcs[0]};
			default: rd_grp = 16'h0000;          // RX0, RX1 (nothing received), invalid
		endcase
	endcase
endfunction

function automatic [4:0] alu_x_slot(input [2:0] c);
	case (c)
		3'd0: alu_x_slot = R_AX0; 3'd1: alu_x_slot = R_AX1; 3'd2: alu_x_slot = R_AR;  3'd3: alu_x_slot = R_MR0;
		3'd4: alu_x_slot = R_MR1; 3'd5: alu_x_slot = R_MR2; 3'd6: alu_x_slot = R_SR0; default: alu_x_slot = R_SR1;
	endcase
endfunction

function automatic [4:0] mac_x_slot(input [2:0] c);
	case (c)
		3'd0: mac_x_slot = R_MX0; 3'd1: mac_x_slot = R_MX1; 3'd2: mac_x_slot = R_AR;  3'd3: mac_x_slot = R_MR0;
		3'd4: mac_x_slot = R_MR1; 3'd5: mac_x_slot = R_MR2; 3'd6: mac_x_slot = R_SR0; default: mac_x_slot = R_SR1;
	endcase
endfunction

function automatic [4:0] sh_x_slot(input [2:0] c);
	case (c)
		3'd0, 3'd1: sh_x_slot = R_SI;
		3'd2: sh_x_slot = R_AR;  3'd3: sh_x_slot = R_MR0; 3'd4: sh_x_slot = R_MR1;
		3'd5: sh_x_slot = R_MR2; 3'd6: sh_x_slot = R_SR0; default: sh_x_slot = R_SR1;
	endcase
endfunction

//----------------------------------------------------------------------------
// Shifter (MAME shift_op / shift_op_imm): {SS, SE, SB, SR} after the op
//----------------------------------------------------------------------------

// The shift taken apart at decode (a clock before the shift), from the shift
// function f and the shift code sc (signed): one barrel shifter does every
// LSHIFT / ASHIFT / NORM as a right shift of a 32-bit value V (a left shift
// shifts V bit-reversed and reverses the result back).
//   {zero, left, arith, vsel, k}: the result is 0; a left shift; a right
//   shift fills with V's sign; V = {x, 0} / {0, x} / x sign-extended /
//   {AC, x, 15'b0}; k the distance
localparam [1:0] V_HI = 2'd0, V_LO = 2'd1, V_SX = 2'd2, V_NM = 2'd3;
function automatic [9:0] sh_dec(input [3:0] f, input [7:0] sc);
	reg signed [8:0] s, ns, sm1;
	reg        pos, lt32, gtm32, zero, left, arith;
	reg  [4:0] n, nm1, k;
	reg  [1:0] vsel;
	begin
		s     = $signed({sc[7], sc});
		ns    = -s;
		sm1   = s - 9'sd1;
		pos   = s > 0;
		lt32  = s < 32;
		gtm32 = s > -32;
		n     = pos ? s[4:0] : ns[4:0];
		nm1   = sm1[4:0];
		left  = 1'b0;
		arith = 1'b0;
		k     = n;
		case (f[3:1])
			3'd0, 3'd1: begin                                   // LSHIFT (HI / LO)
				vsel = f[1] ? V_LO : V_HI;
				left = pos;
				zero = pos ? !lt32 : !gtm32;
			end
			3'd2, 3'd3: begin                                   // ASHIFT (HI / LO)
				vsel  = f[1] ? V_SX : V_HI;
				left  = pos;
				zero  = pos && !lt32;
				arith = !pos;
				if (!pos && !gtm32) k = 5'd31;
			end
			3'd4: begin                                         // NORM (HI)
				vsel  = pos ? V_NM : V_HI;
				left  = !pos;
				zero  = !pos && !gtm32;
				arith = pos;
				if (pos) k = nm1;
			end
			default: begin                                      // NORM (LO)
				vsel = V_LO;
				left = !pos;
				zero = pos ? !lt32 : !gtm32;
			end
		endcase
		sh_dec = {zero, left, arith, vsel, k};
	end
endfunction

function automatic [31:0] rev32(input [31:0] v);
	integer k;
	for (k = 0; k < 32; k = k + 1)
		rev32[k] = v[31 - k];
endfunction

function automatic [64:0] shifter(input [3:0] f, input [9:0] sd, input [15:0] x,
                                  input [31:0] sr_in, input [15:0] se_in, input [15:0] sb_in,
                                  input [7:0] st_in);
	reg               zero, left, arith, fill, inv;
	reg        [1:0]  vsel;
	reg        [4:0]  k, cnt;
	reg        [31:0] v, w, xv, r;
	reg        [63:0] t;
	reg        [15:0] se, sb;
	reg               ss;
	begin
		{zero, left, arith, vsel, k} = sd;
		case (vsel)
			V_HI:    v = {x, 16'h0000};
			V_LO:    v = {16'h0000, x};
			V_SX:    v = {{16{x[15]}}, x};
			default: v = {st_in[AC], x, 15'h0000};
		endcase
		fill = arith && v[31];
		w    = left ? rev32(v) : v;
		t    = {{32{fill}}, w} >> k;
		xv   = zero ? 32'd0 : left ? rev32(t[31:0]) : t[31:0];
		r    = (f >= 4'hC) ? sr_in : f[0] ? (sr_in | xv) : xv;

		// EXP / EXPADJ: one leading-zero count (of x, or of ~x when x is
		// negative; EXP (LO) by SS instead)
		se  = se_in;
		sb  = sb_in;
		ss  = st_in[SS];
		inv = (f == 4'hE) ? st_in[SS] : x[15];
		cnt = lz16(inv ? ~x : x);
		case (f)
			4'hC, 4'hD: begin                                   // EXP (HI), EXP (HIX)
				if (f[0] && st_in[AV]) begin
					se = 16'd1;
					ss = !x[15];
				end
				else begin
					ss = x[15];
					se = 16'd1 - {11'd0, cnt};
				end
			end
			4'hE:                                               // EXP (LO)
				if (se_in == 16'hFFF1)
					se = 16'hFFF1 - {11'd0, cnt};
			4'hF:                                               // EXPADJ (MAME res = cnt - 1)
				if ($signed({11'd0, cnt} - 16'd1) < $signed(16'd0 - sb_in))
					sb = 16'd1 - {11'd0, cnt};
			default: ;
		endcase
		shifter = {ss, se, sb, r};
	end
endfunction

//----------------------------------------------------------------------------
// Internal RAMs (one write port each; a write lands the clock after it is
// requested, long before the next access)
//----------------------------------------------------------------------------

always @(posedge clk) begin
	if (pmw_en) pm_int[pmw_addr] <= pmw_data;
	pm_q <= pm_int[(st == S_TOP) ? pc[9:0] : a_addr[9:0]];
end

always @(posedge clk) begin
	if (dmw_en) dm_int[dmw_addr] <= dmw_data;
	dm_q <= dm_int[a_addr[8:0]];
end

always @(posedge clk) begin
	if (fw_en) ab_fifo[fw_addr] <= fw_data;
	ab_q <= ab_fifo[ab_rd];
end

//----------------------------------------------------------------------------
// DAG register reads. One read port per DAG register file, pointed where
// each state needs it (the states never need two places in one file):
//   S_DEC  the memory access's DAG (I in op[3:2], M in op[1:0], DAG pb), or
//          for a register move 0D / immediate address 8x-9x the register
//          read for the move (MAME read_reg1-2)
//   S_EX1  a dual read's DAG2 (I in op[7:6], M in op[5:4]; JUMP (I4-I7) the
//          same I), else the register a move writes (its I and lmask(L),
//          which a write to L or I needs)
//   S_EX2  the autobuffer's registers (TX1: I and L at ab_i, M at ab_m)
//   else   the autobuffer's I register (ab_ireg: the half-buffer moves)
//----------------------------------------------------------------------------

reg        pb;                     // the memory access's DAG
reg  [1:0] rg_g;                   // the register read for moves and memory writes
reg  [3:0] rg_c;
reg  [1:0] wd_g;                   // the register a move writes (MAME write_reg1-2)
reg  [3:0] wd_c;
always @(*) begin
	pb   = (opc == 8'h11 || opc[7:4] == 4'h5 || opc == 8'h13 || opc[7:4] == 4'h7 ||
	        opc[7:4] == 4'hB || (opc == 8'h09 && op[4]));
	rg_g = (opc == 8'h0D) ? op[9:8] : (opc[7:5] == 3'b100) ? op[19:18] : 2'd0;
	rg_c = (opc == 8'h0D || opc[7:5] == 3'b100 || c_move_am || opc == 8'h10) ? op[3:0] : op[7:4];
	// a DAG register is written by a register move (0D), an immediate load
	// (3x) or a data memory read with immediate address (8x)
	wd_g = (opc == 8'h0D) ? op[11:10] : (opc[7:4] == 4'h3) ? opc[3:2] : op[19:18];
	wd_c = (opc == 8'h0D) ? op[7:4] : op[3:0];
	// the ports' place in S_DEC and S_EX1 is worked out a clock before (dx_q,
	// dxm_q: timing), the rest from the state
	dx_n = (st == S_DEC || st == S_EX1) ? dx_q  : (st == S_EX2) ? ab_i : ab_ireg;
	dx_m = (st == S_DEC || st == S_EX1) ? dxm_q : ab_m;
end

// S_OPW: the decode's place from the opcode as it arrives (the last S_OPW
// clock is the one it arrives in); S_DEC: execute's place from op
wire [23:0] op_in    = f_int ? pm_q : ext_rdata;
wire        op_in_rg = (op_in[23:16] == 8'h0D || op_in[23:21] == 3'b100);   // register read (0D, 8x-9x)
wire        op_in_pb = (op_in[23:16] == 8'h11 || op_in[23:20] == 4'h5 || op_in[23:16] == 8'h13 ||
                        op_in[23:20] == 4'h7 || op_in[23:20] == 4'hB || (op_in[23:16] == 8'h09 && op_in[4]));
wire        op_in_g1 = (op_in[23:16] == 8'h0D) ? op_in[9] : op_in[19];      // its group's bit 1
always @(posedge clk)
	if (st == S_OPW) begin
		dx_q  <= op_in_rg ? {op_in_g1, op_in[1:0]} : {op_in_pb, op_in[3:2]};
		dxm_q <= op_in_rg ? {op_in_g1, op_in[1:0]} : {op_in_pb, op_in[1:0]};
	end
	else if (st == S_DEC) begin
		dx_q  <= (c_dual || opc == 8'h0B) ? {1'b1, op[7:6]} : {wd_g[1], wd_c[1:0]};
		dxm_q <= {1'b1, op[5:4]};
	end

`ifdef VERILATOR
// simulation check: DAG register moves take their value from o_mv, the
// immediate or a data memory word
always @(posedge clk)
	if (!reset && st == S_EX2 && mv_on && (mv_g == 2'd1 || mv_g == 2'd2) && mv_c[3:2] != 2'd3 &&
	    (mv_src != MV_O && mv_src != MV_IMM && mv_src != MV_M1L))
		$display("DV MISMATCH op %06x", op);
// simulation check: the ports read where the decode / execute formulas say
always @(posedge clk)
	if (!reset && st == S_DEC &&
	    (dx_n  != ((opc == 8'h0D || opc[7:5] == 3'b100) ? {rg_g[1], rg_c[1:0]} : {pb, op[3:2]}) ||
	     dx_m  != ((opc == 8'h0D || opc[7:5] == 3'b100) ? {rg_g[1], rg_c[1:0]} : {pb, op[1:0]})))
		$display("DX MISMATCH S_DEC op %06x", op);
	else if (!reset && st == S_EX1 &&
	         (dx_n != ((c_dual || opc == 8'h0B) ? {1'b1, op[7:6]} : {wd_g[1], wd_c[1:0]}) ||
	          dx_m != {1'b1, op[5:4]}))
		$display("DX MISMATCH S_EX1 op %06x", op);
`endif

// the post-modify of the DAG operands (S_EX1: the memory access's; S_ACC:
// a dual read's DAG2)
wire [14:0] cw1 = circ(g1_i, g1_m, g1_b, g1_l);

// the autobuffer's end (base + size) while the ports read at ab_ireg
always @(posedge clk)
	if (st != S_DEC && st != S_EX1 && st != S_EX2)
		ab_end <= {1'b0, dag_b} + {1'b0, ab_size};

//----------------------------------------------------------------------------
// Main state machine
//----------------------------------------------------------------------------

integer k;
reg        tok_use;
reg        tok_nz;                 // tok != 0
reg        ab_left_nz;             // ab_left != 0
reg [23:0] ar;                     // alu() result
reg [64:0] shr;                    // shifter() result
reg [13:0] gi1;                    // the memory access's I (decode)
reg [15:0] rg_v;                   // the register read for moves and memory writes (decode)

//----------------------------------------------------------------------------
// Write back values
//----------------------------------------------------------------------------

// the move's value
reg  [15:0] mv_v;
// a move into a DAG register takes o_mv (0D), the immediate (3x) or a data
// memory word (8x): that value as a 3-way mux (timing: mv_v has 7 ways)
wire [15:0] dv    = (mv_src == MV_IMM) ? mv_imm : (mv_src == MV_M1L) ? m1_q[15:0] : o_mv;
wire [13:0] dv_lm = lmask(dv[13:0]);
// the multiplier (registered operands: a DSP block)
wire signed [33:0] x_mul = $signed(mac_x) * $signed(mac_y);
always @(*)
	case (mv_src)
		MV_O:    mv_v = o_mv;
		MV_SRL:  mv_v = x_sr[15:0];
		MV_SRH:  mv_v = x_sr[31:16];
		MV_XSE:  mv_v = x_se;
		MV_M1H:  mv_v = m1_q[23:8];
		MV_M1L:  mv_v = m1_q[15:0];
		default: mv_v = mv_imm;
	endcase

// MAC accumulate (MAME: rounding looks at the product). One add of three:
// base, the product or its complement, and the rounding constant with the
// subtraction's carry in
wire [47:0] macs = (w_mzb ? 48'd0 : o_mr) + ({{16{x_prod[31]}}, x_prod} ^ {48{w_msub}}) +
                   {32'd0, w_mrnd, 14'd0, w_msub};
wire [47:0] macr = {macs[47:17], macs[16] & !(w_mrnd && x_prod[15:0] == 16'h8000), macs[15:0]};
wire        mac_mv = !((macr[39:31] == 9'h000) || (macr[39:31] == 9'h1ff));

// per data register slot: a dual read's memory word, else the move's value
// (MAME write_reg0: SE and MR2 sign-extend 8 bits, MR1 also sets MR2 to its
// sign; SB 5 bits), else the ALU / MAC / shifter / divide result
reg  [15:0] wv [0:18];
wire [18:0] w_en = w_a | w_m | {11'd0, w_d};
integer kw;
always @(*) begin
	for (kw = 0; kw < 4; kw = kw + 1)
		wv[kw] = w_d[kw] ? m1_q[15:0] : mv_v;
	for (kw = 4; kw < 8; kw = kw + 1)
		wv[kw] = w_d[kw] ? m2_q[23:8] : mv_v;
	wv[R_AY0] = w_d[3'd4] ? m2_q[23:8] : w_m[R_AY0] ? mv_v : x_ay0;
	wv[R_SI]  = mv_v;
	wv[R_SE]  = w_m[R_SE]  ? sext8(mv_v) : x_se;
	wv[R_AR]  = w_m[R_AR]  ? mv_v : x_alu;
	wv[R_MR0] = w_m[R_MR0] ? mv_v : w_sat ? (o_mr[39] ? 16'h0000 : 16'hffff) : macr[15:0];
	wv[R_MR1] = w_m[R_MR1] ? mv_v : w_sat ? (o_mr[39] ? 16'h8000 : 16'h7fff) : macr[31:16];
	wv[R_MR2] = w_m[R_MR2] ? (w_mr2s ? {16{mv_v[15]}} : sext8(mv_v)) :
	            w_sat ? {16{o_mr[39]}} : macr[47:32];
	wv[R_SR0] = w_m[R_SR0] ? mv_v : x_sr[15:0];
	wv[R_SR1] = w_m[R_SR1] ? mv_v : x_sr[31:16];
	wv[R_AF]  = w_afdiv ? x_af : x_alu;
	wv[R_MF]  = macr[31:16];
	wv[R_SB]  = w_m[R_SB]  ? {{11{mv_v[4]}}, mv_v[4:0]} : x_sb;
end

// counter stack push (MAME cntr_stack_push), the new value goes to CNTR
task automatic cntr_push(input [13:0] v);
	begin
		if (cnt_sp != 3'd4) begin
			cnts[cnt_sp[1:0]] <= cntr;
			cnt_sp <= cnt_sp + 3'd1;
			sstat[CNT_EMPTY] <= 1'b0;
		end
		else
			sstat[CNT_OVER] <= 1'b1;
		cntr <= v;
	end
endtask

// PC stack push of a value
task automatic pc_push(input [13:0] v);
	begin
		if (pc_sp != 5'd16) begin
			pcs[pc_sp[3:0]] <= v;
			pc_sp <= pc_sp + 5'd1;
			sstat[PC_EMPTY] <= 1'b0;
		end
		else
			sstat[PC_OVER] <= 1'b1;
	end
endtask

// PC stack pop (the popped value is pcs[pc_sp - 1], or pcs[0] when empty)
task automatic pc_pop;
	if (pc_sp != 5'd0) begin
		pc_sp <= pc_sp - 5'd1;
		if (pc_sp == 5'd1) sstat[PC_EMPTY] <= 1'b1;
	end
endtask

wire [13:0] pc_top = (pc_sp != 5'd0) ? pcs[pc_sp[3:0] - 4'd1] : pcs[0];

// loop stack pop (MAME loop_stack_pop)
task automatic loop_pop;
	if (loop_sp != 3'd0) begin
		loop_sp <= loop_sp - 3'd1;
		if (loop_sp == 3'd1) begin
			loop_on <= 1'b0;
			sstat[LOOP_EMPTY] <= 1'b1;
		end
		else begin
			loop_end  <= loops[loop_sp[1:0] - 2'd2][17:4];
			loop_cond <= loops[loop_sp[1:0] - 2'd2][3:0];
		end
	end
endtask

// counter stack pop (MAME cntr_stack_pop)
task automatic cntr_pop;
	begin
		if (cnt_sp != 3'd0) begin
			cnt_sp <= cnt_sp - 3'd1;
			if (cnt_sp == 3'd1) sstat[CNT_EMPTY] <= 1'b1;
			cntr <= cnts[cnt_sp[1:0] - 2'd1];
		end
		else
			cntr <= cnts[0];
	end
endtask

// status stack pop (MAME stat_stack_pop)
task automatic stat_pop;
	reg [20:0] e;
	begin
		if (stat_sp != 3'd0) begin
			stat_sp <= stat_sp - 3'd1;
			if (stat_sp == 3'd1) sstat[STAT_EMPTY] <= 1'b1;
			e = stats[stat_sp[1:0] - 2'd1];
		end
		else
			e = stats[0];
		mstat <= e[20:14];
		imask <= e[13:8];
		astat <= e[7:0];
	end
endtask

task automatic stat_push;
	if (stat_sp != 3'd4) begin
		stats[stat_sp[1:0]] <= {mstat, imask, astat};
		stat_sp <= stat_sp + 3'd1;
		sstat[STAT_EMPTY] <= 1'b0;
	end
	else
		sstat[STAT_OVER] <= 1'b1;
endtask

// SPORT1 off (MAME: timer reset, DAC disabled)
task automatic ab_stop;
	begin
		ab_on       <= 1'b0;
		ab_due      <= 1'b0;
		ab_blk      <= 1'b0;
		o_run       <= 1'b0;
		o_armed     <= 1'b0;
		ab_rd       <= ab_wr;
		sport1_on   <= 1'b0;
		sport1_data <= 16'h0000;
	end
endtask

// register writes (MAME write_reg0-3) other than to the data registers
// (group 0 and SB: the write back's plan does those). I and L as the plan
// read them: mv_lm = lmask(L), mv_ir = I of the register named. TX1 reads
// the autobuffer's registers through the DAG ports (at ab_i / ab_m in the
// write back)
task automatic wr_ext(input [1:0] g, input [3:0] c, input [15:0] v);
	reg [2:0] n;
	begin
		n = {g[1], c[1:0]};
		case (g)
			// DAG registers: the value as dv (the same as v: these moves take
			// it from o_mv, the immediate or a data memory word)
			2'd1, 2'd2: case (c[3:2])
				2'd0: begin ir[n] <= dv[13:0]; br[n] <= dv[13:0] & mv_lm; end
				2'd1: mr[n] <= dv[13:0];
				2'd2: begin lr[n] <= dv[13:0]; lm[n] <= dv_lm; br[n] <= mv_ir & dv_lm; end
				default: ;
			endcase
			2'd3: case (c)
				4'h0: astat <= v[7:0];
				4'h1: mstat <= v[6:0];
				4'h3: imask <= v[5:0];
				4'h4: icntl <= v[4:0];
				4'h5: cntr_push(v[13:0]);
				4'h7: px <= v[7:0];
				4'hB: begin                                      // TX1 (MAME sound_tx_callback)
					if (c_s1on && c_s1auto[0]) begin
						// I rounded down to 16 (its base follows), the half-buffer
						// timer restarted with this instruction as its first cycle
						ir[ab_i]  <= dag_i & 14'h3FF0;
						br[ab_i]  <= dag_i & 14'h3FF0 & dag_lm;
						ab_ireg   <= ab_i;
						ab_incs   <= dag_m;
						ab_size   <= dag_l;
						ab_per    <= s1_period;
						ab_on     <= (dag_m != 14'd0) && !dag_m[13];
						ab_pcnt   <= 22'd1;
						ab_wcnt   <= 14'd0;
						ab_due    <= 1'b0;
						dv_busy   <= 1'b1;
						dv_n      <= 4'd0;
						dv_r      <= 15'd0;
						dv_q      <= dag_l;
						if (!o_armed) begin
							o_cnt  <= 22'd0;
							o_wait <= 5'd0;
						end
					end
					else
						ab_stop();
				end
				4'hC: begin                                      // IFC
					if (v[1])  lat0 <= 1'b0;
					if (v[2])  lat1 <= 1'b0;
					if (v[5])  lat2 <= 1'b0;
					if (v[7])  lat0 <= 1'b1;
					if (v[8])  lat1 <= 1'b1;
					if (v[11]) lat2 <= 1'b1;
				end
				4'hD: cntr <= v[13:0];                            // OWRCNTR
				4'hF: pc_push(v[13:0]);                           // TOPPCSTACK
				default: ;                                         // SSTAT, SB (data register), RX, TX0: nothing
			endcase
			default: ;                                             // group 0: data registers
		endcase
	end
endtask

// control register write (MAME dcs.cpp adsp_control_w); the RAM takes the
// word the same clock (creg_wen / creg_wv, see below)
task automatic ctl_write(input [4:0] r, input [15:0] v);
	reg [15:0] w;
	begin
		w = (r == C_SYSCTL && v[9]) ? 16'h0000 : v;
		creg_ok[r] <= 1'b1;
		case (r)
			C_PFCTL:   c_pfctl   <= w;
			C_S1AUTO:  c_s1auto  <= {w[11:7], w[1]};
			C_S1SCLK:  c_s1sclk  <= w;
			C_S1CTL:   c_s1int   <= w[14];
			C_TSCALE:  c_tscale  <= w[7:0];
			C_TPERIOD: c_tperiod <= w;
			C_SYSCTL:  c_s1on    <= w[11];
			default: ;
		endcase
		if (r == C_SYSCTL) begin
			if (v[9])
				reboot  <= 1'b1;
			if (!v[11])
				ab_stop();
		end
		if (r == C_S1AUTO && !v[1])
			ab_stop();
		if (r == C_TCOUNT) begin
			tcount     <= v;
			tscale_cnt <= 8'd0;
		end
	end
endtask

// the control register RAM: written in S_ACC, read at a_addr every clock
// (a_addr is set two clocks before S_ACCW reads creg_q)
always @(*) begin
	creg_wen = !reset && st == S_ACC && a_ctl && a_we;
	creg_wv  = (a_addr[4:0] == C_SYSCTL && a_wdata[9]) ? 16'h0000 : a_wdata[15:0];
end
always @(posedge clk) begin
	if (creg_wen) creg[a_addr[4:0]] <= creg_wv;
	creg_q <= creg[a_addr[4:0]];
end

// control register read (MAME adsp_control_r), from what the clock before
// registered: the live timer count, the program flags, else the word
reg        ctl_tc, ctl_pf, ctl_ok;
reg [15:0] ctl_tv;
reg [15:0] ctl_pfc;
reg  [1:0] ctl_flg;
wire [15:0] ctl_w = ctl_ok ? creg_q : 16'h0000;
wire [15:0] ctl_q = ctl_tc ? ctl_tv :
                    ctl_pf ? ((ctl_pfc & ctl_w) | ({13'd0, ctl_flg, 1'b0} & ~ctl_pfc)) : ctl_w;

always @(posedge clk) begin
	ext_req       <= 1'b0;
	boot_req      <= 1'b0;
	dbg_retire    <= 1'b0;
	dbg_irq       <= 1'b0;
	sport1_strobe <= 1'b0;
	tok_use        = 1'b0;

	pmw_en        <= 1'b0;
	dmw_en        <= 1'b0;
	fw_en         <= 1'b0;

	// control register read at the access address (valid the next clock)
	ctl_tc  <= (a_addr[4:0] == C_TCOUNT);
	ctl_pf  <= (a_addr[4:0] == C_PFDATA);
	ctl_ok  <= creg_ok[a_addr[4:0]];
	ctl_tv  <= tcount;
	ctl_pfc <= c_pfctl;
	ctl_flg <= progflags;

	// pin edges (for edge-sensitive interrupts)
	pin0_d <= irq0;
	pin1_d <= irq1;
	pin2_d <= irq2;
	if (irq0 && !pin0_d) lat0 <= 1'b1;
	if (irq1 && !pin1_d) lat1 <= 1'b1;
	if (irq2 && !pin2_d) lat2 <= 1'b1;

	//----------------------------------------------------------------------
	// DAC: one FIFO word per word period of ticks, from 16 periods after the
	// first half buffer came in
	//----------------------------------------------------------------------
	if (dac_reset) begin
		o_run       <= 1'b0;
		o_armed     <= 1'b0;
		ab_rd       <= ab_wr;
		sport1_on   <= 1'b0;
		sport1_data <= 16'h0000;
	end
	else if (tick && o_armed) begin
		if (o_cnt + 22'd1 >= ab_per) begin
			o_cnt <= 22'd0;
			if (!o_run) begin
				o_wait <= o_wait + 5'd1;
				if (o_wait == 5'd15) begin
					o_run     <= 1'b1;
					sport1_on <= 1'b1;
				end
			end
			else if (ab_lvl != 9'd0) begin
				sport1_data   <= ab_q;
				sport1_strobe <= 1'b1;
				ab_rd         <= ab_rd + 9'd1;
			end
		end
		else
			o_cnt <= o_cnt + 22'd1;
	end

	if (reset) begin
		st          <= S_RESET;
		tok         <= 13'd0;
		tok_nz      <= 1'b0;
		booting     <= 1'b0;
		ab_on       <= 1'b0;
		ab_due      <= 1'b0;
		ab_blk      <= 1'b0;
		dv_busy     <= 1'b0;
		creg_ok     <= 32'd0;
		c_pfctl     <= 16'h0000;
		c_s1auto    <= 6'd0;
		c_s1sclk    <= 16'h0000;
		c_s1int     <= 1'b0;
		c_tscale    <= 8'd0;
		c_tperiod   <= 16'h0000;
		c_s1on      <= 1'b0;
		tcount      <= 16'h0000;
		tscale_cnt  <= 8'd0;
		progflags   <= 2'd0;
	end
	else begin
		// count = size / (2 incs) for the half buffer (MAME m_size / (2 * m_incs))
		if (dv_busy) begin : div
			reg [14:0] rem;
			rem = {dv_r[13:0], dv_q[13]};
			if (rem >= {ab_incs, 1'b0}) begin
				dv_r <= rem - {ab_incs, 1'b0};
				dv_q <= {dv_q[12:0], 1'b1};
			end
			else begin
				dv_r <= rem;
				dv_q <= {dv_q[12:0], 1'b0};
			end
			dv_n <= dv_n + 4'd1;
			if (dv_n == 4'd13) begin
				dv_busy  <= 1'b0;
				ab_count <= {dv_q[12:0], rem >= {ab_incs, 1'b0}};
				if ({dv_q[12:0], rem >= {ab_incs, 1'b0}} == 14'd0)
					ab_on <= 1'b0;                     // no words: nothing to time
			end
		end

		case (st)

		//------------------------------------------------------------------
		// reset (MAME device_reset) and boot load
		//------------------------------------------------------------------
		S_RESET: begin
			pc        <= 14'd0;
			loop_on   <= 1'b0;
			mstat     <= 7'd0;
			sstat     <= 8'h55;
			pc_sp     <= 5'd0;
			cnt_sp    <= 3'd0;
			stat_sp   <= 3'd0;
			loop_sp   <= 3'd0;
			imask     <= 6'd0;
			reboot    <= 1'b0;
			flag_out  <= 1'b0;
			flags_out <= 3'd0;
			lat0 <= 1'b0; lat1 <= 1'b0; lat2 <= 1'b0; latt <= 1'b0;
			s1tx_pulse <= 1'b0;
			booting   <= 1'b1;
			boot_addr <= 12'd3;
			boot_req  <= 1'b1;
			st        <= S_BOOTLEN;
		end

		S_BOOTLEN: if (boot_ack) begin
			boot_last <= {boot_data[6:0], 3'b111};          // (n + 1) * 8 - 1
			boot_i    <= 10'd0;
			boot_j    <= 2'd0;
			boot_addr <= 12'd0;
			boot_req  <= 1'b1;
			st        <= S_BOOTW;
		end

		S_BOOTW: if (boot_ack) begin
			if (boot_j != 2'd2) begin
				boot_acc  <= {boot_acc[7:0], boot_data};
				boot_j    <= boot_j + 2'd1;
				boot_addr <= boot_addr + 12'd1;
				boot_req  <= 1'b1;
			end
			else begin
				pmw_en   <= 1'b1;
				pmw_addr <= boot_i;
				pmw_data <= {boot_acc, boot_data};
				if (boot_i == boot_last) begin
					booting <= 1'b0;
					st      <= S_TOP;
				end
				else begin
					boot_i    <= boot_i + 10'd1;
					boot_j    <= 2'd0;
					boot_addr <= boot_addr + 12'd2;               // skip the fourth byte
					boot_req  <= 1'b1;
				end
			end
		end

		//------------------------------------------------------------------
		// instruction boundary (a_addr = pc, a_pm = 1 on entry)
		//------------------------------------------------------------------
		S_TOP: begin
			if (ab_due) begin
				// half buffer due (MAME dcs_irq): its words from I on
				ab_due     <= 1'b0;
				ab_blk     <= 1'b1;
				ab_reg     <= {1'b0, dag_i};                   // (the DAG ports at ab_ireg)
				ab_left    <= ab_count;
				ab_left_nz <= (ab_count != 14'd0);
			end
			else if (ab_blk && ab_left_nz) begin
				a_pm   <= 1'b0;
				a_we   <= 1'b0;
				a_addr <= ab_reg[13:0];
				a_kind <= K_DMA;
				st     <= S_ACC;
			end
			else if (ab_blk) begin
				// I past the words, or back to its base (and the SPORT1
				// transmit interrupt) at the end of the buffer
				ab_blk  <= 1'b0;
				o_armed <= 1'b1;
				if (ab_reg >= ab_end) begin
					ir[ab_ireg] <= dag_b;
					lat1        <= 1'b1;
					s1tx_pulse  <= 1'b1;
				end
				else begin
					ir[ab_ireg] <= ab_reg[13:0];
					br[ab_ireg] <= ab_reg[13:0] & dag_lm;
				end
			end
			else if (irq_any) begin
				// MAME generate_irq: push PC and status, vector, mask
				dbg_irq <= 1'b1;
				pc_push(pc);
				stat_push();
				s1tx_pulse <= 1'b0;
				if (take2) begin
					lat2   <= 1'b0;
					pc     <= 14'h0004;
					imask  <= icntl[4] ? 6'b000000 : 6'b000000;
				end
				else if (take1) begin
					lat1   <= 1'b0;
					pc     <= 14'h0010;
					imask  <= icntl[4] ? (imask & 6'b111000) : 6'b000000;
				end
				else if (take0) begin
					lat0   <= 1'b0;
					pc     <= 14'h0014;
					imask  <= icntl[4] ? (imask & 6'b111100) : 6'b000000;
				end
				else begin
					latt   <= 1'b0;
					pc     <= 14'h0018;
					imask  <= icntl[4] ? (imask & 6'b111110) : 6'b000000;
				end
			end
			else begin
				s1tx_pulse <= 1'b0;
				if (tok_nz || tick) begin
					tok_use = 1'b1;
					ppc     <= pc;
					f_int   <= (pc[13:10] == 4'd0);
					if (pc[13:10] == 4'd0)
						st <= S_OPW;                               // pm_q has the opcode next clock
					else begin
						ext_req  <= 1'b1;
						ext_pm   <= 1'b1;
						ext_we   <= 1'b0;
						ext_addr <= pc;
						st       <= S_OPW;
					end
				end
			end
		end

		//------------------------------------------------------------------
		// opcode arrives: next PC, DO-loop end (MAME, before the instruction)
		//------------------------------------------------------------------
		S_OPW: if (f_int || ext_ack) begin
			op  <= f_int ? pm_q : ext_rdata;
			cls <= classes(f_int ? pm_q : ext_rdata);
			if (!loop_on || pc != loop_end)
				pc <= pc + 14'd1;
			else if (loop_cond == 4'd14) begin
				// NOT CE: count down; at the end pop the counter, then the loop
				if (cntr > 14'd1) begin
					cntr <= cntr - 14'd1;
					pc   <= pc_top;
				end
				else begin
					cntr_pop();
					loop_pop();
					pc_pop();
					pc <= pc + 14'd1;
				end
			end
			else if (cond_flags(loop_cond, astat))
				pc <= pc_top;
			else begin
				loop_pop();
				pc_pop();
				pc <= pc + 14'd1;
			end
			st <= S_DEC;
		end

		//------------------------------------------------------------------
		// decode
		//------------------------------------------------------------------
		S_DEC: begin
			dbg_pc     <= ppc;
			dbg_op     <= op;
			dbg_retire <= 1'b1;

			// condition (NOT CE counts the counter down and pops it at the end)
			if (c_has_cond && op[3:0] == 4'd14) begin
				if (cntr > 14'd1) begin
					cok  <= 1'b1;
					cntr <= cntr - 14'd1;
				end
				else begin
					cok <= 1'b0;
					cntr_pop();
				end
			end
			else
				cok <= cond_flags(op[3:0], astat);

			// operands: one x and one y for whichever unit the instruction
			// uses (an instruction uses the ALU, the MAC or the shifter, never
			// two of them: the units' results are written back only for their
			// own instructions)
			ox_v   = rf[{bk_a, c_shift ? sh_x_slot(op[10:8]) :
			                   (c_am && !am_alu) ? mac_x_slot(op[10:8]) : alu_x_slot(op[10:8])}];
			oy_v   = (op[12:11] == 2'd3) ? 16'h0000 :
			         rf[{bk_m, (c_am && !am_alu) ? ((op[12:11] == 2'd0) ? R_MY0 : (op[12:11] == 2'd1) ? R_MY1 : R_MF) :
			                                       ((op[12:11] == 2'd0) ? R_AY0 : (op[12:11] == 2'd1) ? R_AY1 : R_AF)}];
			o_x   <= ox_v;
			o_y   <= oy_v;
			// the multiplier's own copies of the operands (only the sign bit
			// has logic: MAME mac_prod's signedness), so that they can be
			// the DSP block's input registers
			mac_x <= {mac_xs(op[16:13]) & ox_v[15], ox_v};
			mac_y <= {mac_ys(op[16:13]) & oy_v[15], oy_v};
			o_mr  <= {rf[{bk_m, R_MR2}], rf[{bk_m, R_MR1}], rf[{bk_m, R_MR0}]};
			o_sr  <= {rf[{bk_s, R_SR1}], rf[{bk_s, R_SR0}]};
			o_se  <= rf[{bk_s, R_SE}];
			o_sb  <= rf[{bk_s, R_SB}];
			o_af  <= rf[{bk_a, R_AF}];
			o_ay0 <= rf[{bk_a, R_AY0}];
			// shift code: immediate, or SE
			o_sd  <= sh_dec(op[14:11], c_shimm ? op[7:0] : rf[{bk_s, R_SE}][7:0]);

			// value for moves and memory writes, one register read (MAME
			// read_reg0-3) for all of them: register move 0D (group op[9:8]),
			// immediate address 8x / 9x (group op[19:18]; the 8x reads do not
			// use it), the register op[3:0] names (ALU / MAC with register
			// move, shift with register move: as it is before the shift),
			// else the data register op[7:4] names; A0-BF immediate data
			rg_v = (opc[7:5] == 3'b101) ? op[19:4] : rd_grp(rg_g, rg_c, dag_i, dag_m, dag_l);
			o_mv <= rg_v;

			// DAG post-modify operands: the memory access's DAG (I in op[3:2],
			// M in op[1:0]; DAG2 for program memory, data memory classes 13,
			// 7x, Bx; MODIFY: I in op[4:2]), from the DAG ports (which read
			// there for these classes); execute works them out. A dual
			// read's DAG2 (I in op[7:6], M in op[5:4]) comes through the same
			// ports at execute
			gi1  = dag_i;
			g1_i <= dag_i;
			g1_m <= dag_m;
			g1_b <= dag_b;
			g1_l <= dag_l;
			d1_i <= {pb, op[3:2]};
			d2_i <= {1'b1, op[7:6]};

			// memory plan
			m1_on <= 1'b0;
			m2_on <= 1'b0;
			d1_on <= 1'b0;
			d2_on <= 1'b0;
			m1_pm <= 1'b0;
			m1_we <= 1'b0;
			if (opc == 8'h11 || opc[7:4] == 4'h5) begin
				// program memory through DAG2
				m1_on    <= 1'b1;
				m1_pm    <= 1'b1;
				m1_we    <= (opc == 8'h11) ? op[15] : op[19];
				m1_addr  <= gi1;                                     // (pb = 1)
				m1_wdata <= {rg_v, px};
				d1_on    <= 1'b1;
			end
			else if (opc == 8'h12 || opc[7:4] == 4'h6 || opc[7:4] == 4'hA || c_dual) begin
				// data memory through DAG1 (bit-reversed when MSTAT says so)
				m1_on    <= 1'b1;
				m1_we    <= (opc == 8'h12) ? op[15] : (opc[7:4] == 4'h6) ? op[19] : (opc[7:4] == 4'hA);
				m1_addr  <= mstat[M_REV] ? rev14(gi1) : gi1;          // (pb = 0)
				m1_wdata <= {8'h00, rg_v};
				d1_on    <= 1'b1;
				if (c_dual) begin
					// and program memory through DAG2
					m2_on   <= 1'b1;
					d2_on   <= 1'b1;
				end
			end
			else if (opc == 8'h13 || opc[7:4] == 4'h7 || opc[7:4] == 4'hB) begin
				// data memory through DAG2
				m1_on    <= 1'b1;
				m1_we    <= (opc == 8'h13) ? op[15] : (opc[7:4] == 4'h7) ? op[19] : 1'b1;
				m1_addr  <= gi1;                                     // (pb = 1)
				m1_wdata <= {8'h00, rg_v};
				d1_on    <= 1'b1;
			end
			else if (opc[7:5] == 3'b100) begin
				// data memory, immediate address
				m1_on    <= 1'b1;
				m1_we    <= opc[4];
				m1_addr  <= op[17:4];
				m1_wdata <= {8'h00, rg_v};
			end
			else if (opc == 8'h09)
				d1_on    <= 1'b1;                                    // MODIFY (I, M)
			st <= S_EX1;
		end

		//------------------------------------------------------------------
		// execute: ALU, MAC product, shifter, divide (operands from decode).
		// With a memory access the access starts here too.
		//------------------------------------------------------------------
		S_EX1: begin
			// ALU (AR result saturates when MSTAT says so)
			ar = alu(op[16:13], o_x, o_y, astat, mstat[M_STICKY]);
			x_alu <= (am_alu && !am_f && mstat[M_SAT] && ar[16 + AV]) ?
			         (ar[16 + AC] ? 16'h8000 : 16'h7fff) : ar[15:0];
			x_ast <= ar[23:16];

			// MAC product
			// = mac_prod(op[16:13], o_x, o_y, mstat[M_INT]); the shift after the
			// multiplier keeps x_prod a fabric register (x_prod feeds the
			// accumulate and MV in the write back)
			x_prod <= mstat[M_INT] ? x_mul[31:0] : {x_mul[30:0], 1'b0};

			// shifter (immediate shift code or SE, taken apart at decode)
			shr = shifter(op[14:11], o_sd, o_x, o_sr, o_se, o_sb, astat);
			x_sr <= shr[31:0];
			x_sb <= shr[47:32];
			x_se <= shr[63:48];
			if (c_shift && op[14:12] == 3'b110)                       // EXP / EXP HIX: SS
				x_ast <= {shr[64], astat[6:0]};
			else if (c_shift)
				x_ast <= astat;

			// DIVS / DIVQ
			if (opc == 8'h06) begin
				x_ast <= {astat[7:6], o_x[15] ^ o_y[15], astat[4:0]};
				x_af  <= {o_y[14:0], o_ay0[15]};
				x_ay0 <= {o_ay0[14:0], o_x[15] ^ o_y[15]};
			end
			else if (opc == 8'h07) begin : divq
				reg [16:0] r;
				reg [15:0] t;
				r = astat[AQ] ? ({1'b0, o_af} + {1'b0, o_x}) : ({1'b0, o_af} - {1'b0, o_x});
				t = r[15:0] ^ o_x;
				x_ast <= {astat[7:6], t[15], astat[4:0]};
				x_af  <= {r[14:0], o_ay0[15]};
				x_ay0 <= {o_ay0[14:0], ~t[15]};
			end

			// DAG post-modify (MAME modify_address)
			d1_v <= cw1[13:0];
			// a dual read's DAG2 (and JUMP (I4-I7)'s I) into the DAG
			// operands, read through the DAG ports: its post-modify is
			// worked out in the first access (S_ACC), its I is the program
			// memory address
			if (c_dual || opc == 8'h0B) begin
				g1_i <= dag_i;
				g1_m <= dag_m;
				g1_b <= dag_b;
				g1_l <= dag_l;
			end
			if (c_dual)
				m2_addr <= dag_i;

			//--------------------------------------------------------------
			// the write back's plan, in the order the write back had it
			// (a later write to a register wins: a move over the ALU / MAC
			// / shifter result, a dual read over both)
			//--------------------------------------------------------------
			pa     = 19'd0;
			pm     = 19'd0;
			pd     = 8'd0;
			p_mvon = 1'b0;
			p_g    = 2'd0;
			p_c    = op[7:4];
			p_src  = MV_O;
			w_afdiv  <= 1'b0;
			w_sat    <= 1'b0;
			w_ast_x  <= 1'b0;
			w_ast_mv <= 1'b0;

			// ALU / MAC with an unconditional class, or a condition that holds
			if (c_am && (!c_cond_am || cok)) begin
				if (am_alu) begin
					if (am_f) pa[R_AF] = 1'b1;
					else      pa[R_AR] = 1'b1;
					w_ast_x <= 1'b1;
				end
				else if (op[16:13] != 4'd0) begin
					if (am_f) pa[R_MF] = 1'b1;
					else begin
						pa[R_MR0] = 1'b1; pa[R_MR1] = 1'b1; pa[R_MR2] = 1'b1;
						w_ast_mv <= 1'b1;
					end
				end
			end
			// MAC accumulate: subtract, round, from zero
			w_msub <= (op[16:13] == 4'h3 || op[16:15] == 2'b11);
			w_mrnd <= (op[16:15] == 2'b00);
			w_mzb  <= (op[16:13] == 4'h1 || op[16:13] == 4'h4 || op[16:13] == 4'h5 ||
			           op[16:13] == 4'h6 || op[16:13] == 4'h7);

			// shifter
			if (c_shift && (opc != 8'h0E || cok)) begin
				if (op[14:11] < 4'hC) begin
					pa[R_SR0] = 1'b1; pa[R_SR1] = 1'b1;           // LSHIFT / ASHIFT / NORM
				end
				else if (opc != 8'h0F) begin
					pa[R_SE] = 1'b1; pa[R_SB] = 1'b1;             // EXP, EXP HIX, EXP LO, EXPADJ
					w_ast_x <= 1'b1;
				end
			end

			case (opc)
				8'h05: if (astat[MV]) begin                    // SAT MR
					pa[R_MR0] = 1'b1; pa[R_MR1] = 1'b1; pa[R_MR2] = 1'b1;
					w_sat <= 1'b1;
				end
				8'h06, 8'h07: begin                            // DIVS, DIVQ
					pa[R_AF] = 1'b1; pa[R_AY0] = 1'b1;
					w_afdiv <= 1'b1;
					w_ast_x <= 1'b1;
				end
				8'h0D: begin                                   // register move
					p_mvon = 1'b1; p_g = op[11:10];
				end
				8'h10: begin                                   // shift with register move (after the shift)
					p_mvon = 1'b1;
					p_src  = (op[3:0] == 4'hE) ? MV_SRL : (op[3:0] == 4'hF) ? MV_SRH :
					         (op[3:0] == 4'h9 && op[14:11] >= 4'hC) ? MV_XSE : MV_O;
				end
				8'h11: if (!op[15]) begin                      // shift with program memory read
					p_mvon = 1'b1; p_src = MV_M1H;
				end
				8'h12, 8'h13: if (!op[15]) begin               // shift with data memory read
					p_mvon = 1'b1; p_src = MV_M1L;
				end
				default: ;
			endcase
			// ALU/MAC with register move (after the op, value from before)
			if (c_move_am)
				p_mvon = 1'b1;
			// immediate loads
			if (opc[7:4] == 4'h3) begin
				p_mvon = 1'b1; p_g = opc[3:2]; p_c = op[3:0]; p_src = MV_IMM;
			end
			if (opc[7:4] == 4'h4) begin
				p_mvon = 1'b1; p_c = op[3:0]; p_src = MV_IMM;
			end
			// memory reads into registers (after the op)
			if (opc[7:4] == 4'h5 && !op[19]) begin
				p_mvon = 1'b1; p_src = MV_M1H;
			end
			if ((opc[7:4] == 4'h6 || opc[7:4] == 4'h7) && !op[19]) begin
				p_mvon = 1'b1; p_src = MV_M1L;
			end
			if (opc[7:4] == 4'h8) begin
				p_mvon = 1'b1; p_g = op[19:18]; p_c = op[3:0]; p_src = MV_M1L;
			end
			// dual read: AX0 / AX1 / MX0 / MX1 from data memory, AY0 / AY1 /
			// MY0 / MY1 from program memory
			if (c_dual) begin
				pd[{1'b0, op[19:18]}] = 1'b1;
				pd[{1'b1, op[21:20]}] = 1'b1;
			end

			// the move's data register (group 0; SB in group 3)
			if (p_mvon && p_g == 2'd0) begin
				case (p_c)
					4'hC:    begin pm[R_MR1] = 1'b1; pm[R_MR2] = 1'b1; end
					default: pm[{1'b0, p_c}] = 1'b1;
				endcase
			end
			if (p_mvon && p_g == 2'd3 && p_c == 4'h6)
				pm[R_SB] = 1'b1;

			w_a     <= pa;
			w_m     <= pm;
			w_d     <= pd;
			w_mr2s  <= (p_c == 4'hC);
			wbk     <= mstat[M_BANK];
			mv_on   <= p_mvon;
			mv_g    <= p_g;
			mv_c    <= p_c;
			mv_src  <= p_src;
			mv_imm  <= (opc[7:4] == 4'h3) ? sext14({2'b00, op[17:4]}) : op[19:4];
			mv_lm   <= dag_lm;                                 // (the DAG ports at the move's register)
			mv_ir   <= dag_i;

			if (m1_on) begin
				a_pm    <= m1_pm;
				a_we    <= m1_we;
				a_addr  <= m1_addr;
				a_wdata <= m1_wdata;
				a_kind  <= K_M1;
				st      <= S_ACC;
			end
			else
				st <= S_EX2;
		end

		//------------------------------------------------------------------
		// memory access (a_* set by the state before)
		//------------------------------------------------------------------
		S_ACC: begin
			d2_v <= cw1[13:0];                                 // (a dual read's DAG2, see S_EX1)
			if (a_int_pm) begin
				pmw_en   <= a_we;
				pmw_addr <= a_addr[9:0];
				pmw_data <= a_wdata;
			end
			else if (a_int_dm) begin
				dmw_en   <= a_we;
				dmw_addr <= a_addr[8:0];
				dmw_data <= a_wdata[15:0];
			end
			else if (a_ctl) begin
				if (a_we) ctl_write(a_addr[4:0], a_wdata[15:0]);
				else if (a_addr[4:0] == C_PFDATA) progflags <= progflags ^ 2'b11;
			end
			else begin
				ext_req   <= 1'b1;
				ext_pm    <= a_pm;
				ext_we    <= a_we;
				ext_addr  <= a_addr;
				ext_wdata <= a_wdata;
			end
			st <= S_ACCW;
		end

		S_ACCW: if (!a_ext || ext_ack) begin : accw
			reg [23:0] q;
			q = a_int_pm ? pm_q : a_int_dm ? {8'h00, dm_q} : a_ctl ? {8'h00, ctl_q} : ext_rdata;
			case (a_kind)
				K_M1: begin
					m1_q <= q;
					if (m2_on) begin
						a_pm   <= 1'b1;
						a_we   <= 1'b0;
						a_addr <= m2_addr;
						a_kind <= K_M2;
						st     <= S_ACC;
					end
					else
						st <= S_EX2;
				end
				K_M2: begin
					m2_q <= q;
					st   <= S_EX2;
				end
				default: begin
					// a half-buffer word to the FIFO (MAME: reg += m_incs, no wrap)
					fw_en   <= 1'b1;
					fw_addr <= ab_wr;
					fw_data <= q[15:0];
					ab_wr   <= ab_wr + 9'd1;
					ab_reg     <= ab_reg + {ab_incs[13], ab_incs};
					ab_left    <= ab_left - 14'd1;
					ab_left_nz <= (ab_left != 14'd1);
					st         <= S_TOP;
				end
			endcase
		end

		//------------------------------------------------------------------
		// write back
		//------------------------------------------------------------------
		S_EX2: begin
			// DAG post-modify (MODIFY too)
			if (d1_on) ir[d1_i] <= d1_v;
			if (d2_on) ir[d2_i] <= d2_v;

			// data registers, as the plan has them (bank of the instruction)
			for (k = 0; k < 19; k = k + 1)
				if (w_en[k]) rf[(wbk ? 32 : 0) + k] <= wv[k];

			// ASTAT from the ALU / shifter / divide, MV from the accumulate
			if (w_ast_x)  astat     <= x_ast;
			if (w_ast_mv) astat[MV] <= mac_mv;

			// per instruction
			case (opc)
				8'h02: if (!op[15] && cok) begin               // FLAG OUT (IDLE: nothing)
					if (op[5]) flag_out <= 1'b0;
					if (op[4]) flag_out <= ~flag_out;
					if (op[7]) flags_out[0] <= 1'b0;
					if (op[6]) flags_out[0] <= ~flags_out[0];
					if (op[9]) flags_out[1] <= 1'b0;
					if (op[8]) flags_out[1] <= ~flags_out[1];
					if (op[11]) flags_out[2] <= 1'b0;
					if (op[10]) flags_out[2] <= ~flags_out[2];
				end
				8'h03: if (!op[1]) begin                       // jump / call on FLAG IN (always 0)
					if (op[0]) pc_push(pc);
					pc <= {op[3:2], op[15:4]};
				end
				8'h04: begin                                   // stack control
					if (op[4]) pc_pop();
					if (op[3]) loop_pop();
					if (op[2]) cntr_pop();
					if (op[1]) begin
						if (op[0]) stat_pop();
						else       stat_push();
					end
				end
				8'h0A: if (cok) begin                          // RTS / RTI
					pc <= pc_top;
					pc_pop();
					if (op[4]) stat_pop();
				end
				8'h0B: if (cok) begin                          // JUMP / CALL (I4-I7)
					if (op[4]) pc_push(pc);
					pc <= g1_i;                                // (I4-I7 as execute read it)
				end
				8'h0C: begin                                   // mode control
					mstat <= {op[3]  ? op[2]  : mstat[M_GO],
					          op[15] ? op[14] : mstat[M_TIMER],
					          op[13] ? op[12] : mstat[M_INT],
					          op[11] ? op[10] : mstat[M_SAT],
					          op[9]  ? op[8]  : mstat[M_STICKY],
					          op[7]  ? op[6]  : mstat[M_REV],
					          op[5]  ? op[4]  : mstat[M_BANK]};
					if (op[15] && op[14] && !mstat[M_TIMER]) tscale_cnt <= 8'd0;
				end
				8'h0D:                                         // register move: reading TOPPCSTACK pops
					if (op[9:8] == 2'd3 && op[3:0] == 4'hF) pc_pop();
				8'h11: if (!op[15])                            // shift with program memory read
					px <= m1_q[7:0];
				8'h14, 8'h15, 8'h16, 8'h17: begin              // DO ... UNTIL
					if (loop_sp != 3'd4) begin
						loops[loop_sp[1:0]] <= op[17:0];
						loop_sp   <= loop_sp + 3'd1;
						loop_on   <= 1'b1;
						loop_end  <= op[17:4];
						loop_cond <= op[3:0];
						sstat[LOOP_EMPTY] <= 1'b0;
					end
					else
						sstat[LOOP_OVER] <= 1'b1;
					pc_push(pc);
				end
				8'h18, 8'h19, 8'h1A, 8'h1B: if (cok)          // JUMP
					pc <= op[17:4];
				8'h1C, 8'h1D, 8'h1E, 8'h1F: if (cok) begin    // CALL
					pc_push(pc);
					pc <= op[17:4];
				end
				default: ;
			endcase

			// register moves into the other registers (DAG, status, stacks,
			// SPORT1, interrupts), after the op as the data registers
			if (mv_on)
				wr_ext(mv_g, mv_c, mv_v);

			// PX from memory reads
			if (opc[7:4] == 4'h5 && !op[19])
				px <= m1_q[7:0];
			if (opc[7:4] == 4'h9 && op[19:18] == 2'd3 && op[3:0] == 4'hF)
				pc_pop();                                      // DM(addr) = TOPPCSTACK pops
			if (c_dual)
				px <= m2_q[7:0];

			// the next fetch, or a reboot
			if (reboot)
				st <= S_RESET;
			else
				st <= S_TOP;
		end

		default: st <= S_RESET;
		endcase

		// instruction cycles (as MAME counts them): the timer, the half-buffer
		// timer (the instruction starting now is counted)
		if (tok_use) begin
			if (mstat[M_TIMER]) begin
				if (tscale_cnt >= c_tscale) begin
					tscale_cnt <= 8'd0;
					if (tcount == 16'd0) begin
						tcount <= c_tperiod;
						latt   <= 1'b1;
					end
					else
						tcount <= tcount - 16'd1;
				end
				else
					tscale_cnt <= tscale_cnt + 8'd1;
			end
			if (ab_on) begin
				if (ab_pcnt + 22'd1 >= ab_per) begin
					ab_pcnt <= 22'd0;
					if (ab_wcnt + 14'd1 >= ab_count) begin
						ab_wcnt <= 14'd0;
						ab_due  <= 1'b1;
					end
					else
						ab_wcnt <= ab_wcnt + 14'd1;
				end
				else
					ab_pcnt <= ab_pcnt + 22'd1;
			end
		end

		// tokens: one per tick, one per instruction started
		case ({tick, tok_use})
			2'b10: begin
				if (tok != 13'h1FFF) tok <= tok + 13'd1;
				tok_nz <= 1'b1;
			end
			2'b01: begin
				tok    <= tok - 13'd1;
				tok_nz <= (tok != 13'd1);
			end
			default: ;
		endcase
	end
end

endmodule
