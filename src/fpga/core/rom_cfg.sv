//============================================================================
//  rom_cfg - per-game configuration registers (bridge 0x10000000-0x100000FF)
//
//  What the MiSTer core gets from the MRA's ROM index 1 (and its game-id
//  table), decoded. The instance JSON's memory_writes write them during boot,
//  before the data slots load (src/tools/build_rom.py --json prints them for
//  any Wolf Unit MRA). Their power-up values are UMK3 rev 1.2's, so a boot
//  without memory_writes still runs UMK3.
//
//  32-bit registers (bridge big-endian words, the value as written). The
//  first seven follow agent 2's packaging draft; the rest are appended.
//   0x00 GFX_LO  graphics slots 0-3: byte n = packed 4 MB slot of MAME's
//   0x04 GFX_HI  graphics slots 4-7  video region slot n, FF = empty
//                (MRA config bytes 1-4 and 5-8, little endian)
//   0x08 YEAR    [11:0] the year the security PIC reports (binary, e.g. 1994)
//   0x0C FLAGS   [0] io_remap (WWF)  [1] pal_ring (UMK3)  [2] UMK3 Plus
//                [3] wide (Mortal Kombat Trilogy: 2 MB program, 8 MB sound,
//                32 MB graphics in the SDRAM column half at 0x2000000)
//   0x10 ALT     [11:0] the MRA's patched program copy, 8 KB units (0: none);
//                the board runs it (prog_base) only while the option input
//                opt_prog_alt_74 is set at reset, else prog_base is 0
//   0x14 DSW     [15:0] MAME's default DIP switch word
//   0x18 GAME    [2:0] game id (0 MK3, 1 UMK3, 2 WWF, 3 Open Ice,
//                4 NBA Hangtime / Maximum Hangtime, 5 Rampage World Tour)
//                [5:4] control layout (0 MK: 2P 6 buttons, 1 WWF, 2 4P, 3 3P)
//   0x1C AT_A0   [18:0] attract sound unit 0: program ROM word index
//   0x20 AT_W0   [15:0] ... the word it becomes (0: no unit)
//   0x24 AT_A1   [18:0] attract sound unit 1
//   0x28 AT_W1   [15:0]
//   0x2C-0x38 DIF_A0-3 [18:0] Fixed AI Difficulty call sites (0: none)
//   0x3C STAGE   [18:0] Stage Order site, [23] kind, [28:24] register
//   0x40 LVL     [15:0] the CPU level word in main RAM (0: none)
//   0x80 STATUS  read only (the others are write-only, read 0):
//                [0] ROM loaded, [1] download FIFO overflow, [2] board in reset
//  Reads of other addresses in the block return 0.
//
//  The board sees copies in clk_sys that follow the bridge registers only
//  while the board is in reset (the bridge writes them during boot, long
//  before the board leaves reset), so they are constant while it runs; the
//  SDC cuts the paths from them (q_* registers).
//
//  Copyright (C) 2026 - GPL-3.0-or-later
//============================================================================

`default_nettype none

module rom_cfg (
    // ---- bridge (clk_74a)
    input  wire        clk_74a,
    input  wire [31:0] bridge_addr,
    input  wire        bridge_wr,
    input  wire [31:0] bridge_wr_data,
    output reg  [31:0] rd_data = 32'd0,   // registered read data for the bridge read mux
    output reg         rd_hit  = 1'b0,    // bridge_addr is in 0x100000xx (registered)
    input  wire        st_loaded_74,      // status bits (any domain; read back only)
    input  wire        st_overflow_74,
    input  wire        st_reset_74,
    input  wire        opt_prog_alt_74,   // option: run the patched program copy (if the game has one)

    // ---- board (clk_sys), constant while the board runs
    input  wire        clk_sys,
    input  wire        board_reset,
    output reg   [2:0] q_game_id   = 3'd1,
    output reg   [1:0] q_layout    = 2'd0,
    output reg         q_pal_ring  = 1'b1,
    output reg         q_io_remap  = 1'b0,
    output reg         q_plus      = 1'b0,
    output reg         q_wide      = 1'b0,
    output wire        wide_74,          // FLAGS[3], same clock as the bridge (for rom_loader)
    output reg  [11:0] q_year      = 12'd1994,
    output reg  [63:0] q_gfx_slots = 64'hFFFF_04FF_0302_0100,
    output reg  [24:13] q_prog_base = 12'd0,
    output reg  [15:0] q_dsw       = 16'hFD7D,
    output reg  [18:0] q_at_a0     = 19'h1BDEE,
    output reg  [15:0] q_at_w0     = 16'hC000,
    output reg  [18:0] q_at_a1     = 19'd0,
    output reg  [15:0] q_at_w1     = 16'd0,
    output reg  [75:0] q_dif_a     = 76'd0,
    output reg  [18:0] q_st_a      = 19'h01101,
    output reg         q_st_kind   = 1'b1,
    output reg   [4:0] q_st_reg    = 5'd0,
    output reg  [15:0] q_lvl_wa    = 16'h6227
);

// ---------------------------------------------------------------- bridge registers
// Only the bits the board uses are kept. Power-up values: UMK3 rev 1.2
// (MRA rom index 1; build_rom.py prints the same values).
reg  [63:0] r_gfx   = 64'hFFFF_04FF_0302_0100;
reg  [11:0] r_year  = 12'd1994;
reg   [3:0] r_flags = 4'b0010;          // pal_ring; [3] is Trilogy wide mode
reg  [11:0] r_alt   = 12'hC81;          // patched copy at 0x1902000
reg  [15:0] r_dsw   = 16'hFD7D;
reg   [5:0] r_game  = 6'h01;            // UMK3, layout MK
reg  [18:0] r_at_a0 = 19'h1BDEE;
reg  [15:0] r_at_w0 = 16'hC000;
reg  [18:0] r_at_a1 = 19'd0;
reg  [15:0] r_at_w1 = 16'd0;
reg  [75:0] r_dif   = 76'd0;
reg  [24:0] r_stage = {1'b1, 5'd0, 19'h01101};   // {kind, register, site}
reg  [15:0] r_lvl   = 16'h6227;

wire blk = (bridge_addr[31:8] == 24'h100000);

always @(posedge clk_74a) begin
    if (bridge_wr && blk && !bridge_addr[7]) begin
        case (bridge_addr[6:2])
        5'd0:  r_gfx[31:0]  <= bridge_wr_data;
        5'd1:  r_gfx[63:32] <= bridge_wr_data;
        5'd2:  r_year  <= bridge_wr_data[11:0];
        5'd3:  r_flags <= bridge_wr_data[3:0];
        5'd4:  r_alt   <= bridge_wr_data[11:0];
        5'd5:  r_dsw   <= bridge_wr_data[15:0];
        5'd6:  r_game  <= bridge_wr_data[5:0];
        5'd7:  r_at_a0 <= bridge_wr_data[18:0];
        5'd8:  r_at_w0 <= bridge_wr_data[15:0];
        5'd9:  r_at_a1 <= bridge_wr_data[18:0];
        5'd10: r_at_w1 <= bridge_wr_data[15:0];
        5'd11: r_dif[18:0]  <= bridge_wr_data[18:0];
        5'd12: r_dif[37:19] <= bridge_wr_data[18:0];
        5'd13: r_dif[56:38] <= bridge_wr_data[18:0];
        5'd14: r_dif[75:57] <= bridge_wr_data[18:0];
        5'd15: r_stage <= {bridge_wr_data[23], bridge_wr_data[28:24], bridge_wr_data[18:0]};
        5'd16: r_lvl   <= bridge_wr_data[15:0];
        default: ;
        endcase
    end

    // the configuration registers are write-only (reads give 0); STATUS reads back
    rd_hit  <= blk;
    rd_data <= (bridge_addr[7:2] == 6'h20) ? {29'd0, st_reset_74, st_overflow_74, st_loaded_74} : 32'd0;
end

// ---------------------------------------------------------------- board copies
// Follow the bridge registers while the board is in reset. The source
// registers are in clk_74a (an asynchronous clock group): they are static
// by the time the board leaves reset, which happens thousands of clocks
// after the last memory write.
always @(posedge clk_sys) begin
    if (board_reset) begin
        q_game_id   <= r_game[2:0];
        q_layout    <= r_game[5:4];
        q_io_remap  <= r_flags[0];
        q_pal_ring  <= r_flags[1];
        q_plus      <= r_flags[2];
        q_wide      <= r_flags[3];
        q_year      <= r_year;
        q_gfx_slots <= r_gfx;
        q_prog_base <= (opt_prog_alt_74 && r_alt != 12'd0) ? r_alt : 12'd0;
        q_dsw       <= r_dsw;
        q_at_a0     <= r_at_a0;
        q_at_w0     <= r_at_w0;
        q_at_a1     <= r_at_a1;
        q_at_w1     <= r_at_w1;
        q_dif_a     <= r_dif;
        q_st_a      <= r_stage[18:0];
        q_st_reg    <= r_stage[23:19];
        q_st_kind   <= r_stage[24];
        q_lvl_wa    <= r_lvl;
    end
end

assign wide_74 = r_flags[3];

endmodule
`default_nettype wire
