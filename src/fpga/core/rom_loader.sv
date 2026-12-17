//============================================================================
//  rom_loader - game ROM file (data slot 1) from the APF bridge into SDRAM,
//  main RAM clear and the board's reset sequence
//
//  What the MiSTer top level (Arcade-Midway-Wolf-Unit.sv) does, on the Pocket:
//    - The ROM file is the MRA's ROM index 0 image, byte for byte (see
//      src/tools/build_rom.py). The data slot loads it at bridge address 0,
//      so bridge address = file offset = SDRAM byte address. Regions:
//        0x0000000 program ROM, 1 MB          0x0100000 DCS sound ROMs, 4 MB
//        0x0500000 security PIC, 8 KB         0x0502000 graphics, 4 MB slots
//        then (UMK3 only) the patched program copy at the ALT register's base
//      Main RAM is the top 512 KB of the low 32 MB (0x1F80000-0x1FFFFFF).
//      A stock ROM file never reaches it.
//      Mortal Kombat Trilogy (FLAGS[3], wide_74, set before the slot loads):
//        0x000000 program 2 MB, 0x200000 sound 8 MB, 0xA00000 graphics 32 MB.
//        Graphics are stored at SDRAM 0x2000000 (column A9). The file itself
//        is one 42 MB image and does not cover main RAM.
//    - MiSTer's ioctl gives 16-bit words {byte 2n+1, byte 2n} at byte address
//      2n. The bridge gives 32-bit big-endian words: file bytes 4n..4n+3 in
//      bridge_wr_data[31:24]..[7:0]. Each bridge word becomes two SDRAM word
//      writes: {b1, b0} at 4n, then {b3, b2} at 4n+2.
//    - After the download main RAM is cleared to 0 (MAME starts with it
//      zeroed), then the board leaves reset.
//
//  Ordering and rate:
//    - The bridge cannot be stalled. Every bridge write is one SPI
//      transaction of 8 bytes (address + data) at 2 bits per bridge SPI
//      clock, each byte crossing into clk_74a through a 3-flop synchroniser
//      (apf/io_bridge_peripheral.v), so bridge writes are at least 32 clk_74a
//      (431 ns) apart, in practice about 64 (KB-028: a byte per 8 clocks).
//      Draining one word takes two SDRAM writes of 7 clk_sys each through
//      sdram.sv's write channel (IDLE, WAIT, RW1, IDLE_4..IDLE_1) plus one
//      clock of handshake: 16 clk_sys = 167 ns, plus at most one refresh
//      (7 clocks every 740). The board is held in reset during the download,
//      so no other SDRAM channel competes. The drain is > 2.5x the fastest
//      possible bridge rate, so the 32-entry FIFO never holds more than a
//      couple of words; a sticky overflow flag reports it if it ever did.
//    - KB-076: dataslot_allcomplete can overtake words still in the FIFO.
//      Its rising edge queues a fence entry behind the data; the clk_sys
//      side starts the RAM clear only when it pops the fence, i.e. after
//      every earlier word was written. A fence with no ROM data since the
//      last clear (allcomplete rises again after a save flush) is ignored.
//    - The SDRAM controller needs ~126 us after PLL lock for its power-up
//      sequence; status_boot_done (boot_done_74) is held off for ~880 us
//      after lock so the Pocket sends no slot data before that.
//
//  Copyright (C) 2026 - GPL-3.0-or-later
//============================================================================

`default_nettype none

module rom_loader #(
    parameter [25:0] RAM_BASE = 26'h1F8_0000     // main RAM, 512 KB = 256 K words
)(
    // ---- bridge side (clk_74a)
    input  wire        clk_74a,
    input  wire [31:0] bridge_addr,
    input  wire        bridge_wr,
    input  wire [31:0] bridge_wr_data,
    input  wire        dataslot_allcomplete,
    input  wire        apf_reset_n,          // core_bridge_cmd reset_n (Reset Enter / Exit)
    input  wire        soft_reset_74,        // extra reset request (e.g. an interact Reset), level, clk_74a
    input  wire        pll_locked,           // asynchronous
    input  wire        wide_74,              // Trilogy layout (rom_cfg FLAGS[3])
    output reg         boot_done_74 = 1'b0,  // to core_bridge_cmd status_boot_done / status_setup_done
    output reg         dl_overflow_74 = 1'b0,// sticky: a bridge word met a full FIFO (should never happen)

    // ---- board side (clk_sys)
    input  wire        clk_sys,
    output reg  [25:1] sd_wr_addr = 25'd0,   // sdram.sv write channel
    output reg  [15:0] sd_wr_data = 16'd0,
    output reg         sd_wr_req  = 1'b0,
    input  wire        sd_wr_ack,
    output reg         board_reset = 1'b1,   // the Wolf board's and DCS's reset (registered)
    output reg         rom_loaded  = 1'b0    // ROM in SDRAM and main RAM cleared
);

// ============================================================ clk_74a side
wire rom_wr = bridge_wr && (bridge_addr[31:26] == 6'd0);

// Trilogy's graphics start at file offset 0xA00000 and go to SDRAM 0x2000000.
localparam [25:0] WIDE_GFX = 26'h0A0_0000;
localparam [25:0] WIDE_SD  = 26'h200_0000;
wire [25:0] file_off = bridge_addr[25:0];
wire [25:0] sd_byte  = (wide_74 && (file_off >= WIDE_GFX)) ? (WIDE_SD + (file_off - WIDE_GFX)) : file_off;

reg  [2:0]  lock_s = 3'd0;
reg  [16:0] boot_cnt = 17'd0;
always @(posedge clk_74a) begin
    lock_s <= {lock_s[1:0], pll_locked};
    if (!lock_s[2]) begin
        boot_cnt     <= 17'd0;
        boot_done_74 <= 1'b0;
    end
    else if (!boot_cnt[16]) boot_cnt <= boot_cnt + 17'd1;    // 65536 clk_74a = 883 us
    else boot_done_74 <= 1'b1;
end

// fence: queued on the rising edge of dataslot_allcomplete, behind the data
reg  ac_d = 1'b0;
reg  fence_pend = 1'b0;
wire fifo_full;
wire push_fence = fence_pend && !rom_wr && !fifo_full;
always @(posedge clk_74a) begin
    ac_d <= dataslot_allcomplete;
    if (dataslot_allcomplete && !ac_d) fence_pend <= 1'b1;
    else if (push_fence)               fence_pend <= 1'b0;
    if (rom_wr && fifo_full) dl_overflow_74 <= 1'b1;
end

// FIFO entry: {fence, SDRAM byte address [25:2], data}
wire [56:0] fifo_d = rom_wr ? {1'b0, sd_byte[25:2], bridge_wr_data} : {1'b1, 24'd0, 32'd0};
wire [56:0] fifo_q;
wire        fifo_empty;
reg         fifo_rd = 1'b0;

dcfifo #(
    .intended_device_family ( "Cyclone V" ),
    .lpm_numwords ( 32 ), .lpm_widthu ( 5 ), .lpm_width ( 57 ),
    .lpm_showahead ( "ON" ), .lpm_type ( "dcfifo" ),
    .overflow_checking ( "ON" ), .underflow_checking ( "ON" ),
    .rdsync_delaypipe ( 4 ), .wrsync_delaypipe ( 4 ), .use_eab ( "ON" )
) dl_fifo (
    .wrclk ( clk_74a ), .wrreq ( rom_wr | push_fence ), .data ( fifo_d ), .wrfull ( fifo_full ),
    .rdclk ( clk_sys ), .rdreq ( fifo_rd ), .q ( fifo_q ), .rdempty ( fifo_empty ),
    .aclr ( 1'b0 ), .rdfull ( ), .wrempty ( ), .rdusedw ( ), .wrusedw ( )
);

// ============================================================ clk_sys side
reg  rst_74 = 1'b1;                 // APF reset or soft reset, one clk_74a register
always @(posedge clk_74a) rst_74 <= ~apf_reset_n | soft_reset_74;
reg  [2:0] rst_s  = 3'b111;
reg  [2:0] lock_y = 3'b000;
always @(posedge clk_sys) begin
    rst_s  <= {rst_s[1:0], rst_74};
    lock_y <= {lock_y[1:0], pll_locked};
end

wire        sd_busy = (sd_wr_req != sd_wr_ack);
reg         half = 1'b0;            // the second 16-bit half of the last bridge word is due
reg  [15:0] w_lo;                   // its data {b3, b2}
reg         dirty = 1'b0;           // ROM data arrived since the last RAM clear
reg         clearing = 1'b0;
reg  [17:0] clr_a = 18'd0;          // main RAM word being cleared
reg         clr_done = 1'b0;        // the last clear write is out; wait for its ack

always @(posedge clk_sys) begin
    fifo_rd <= 1'b0;
    if (clr_done && !sd_busy) begin
        clr_done   <= 1'b0;
        rom_loaded <= ~dirty;           // new data during the clear: wait for its fence
    end
    if (!sd_busy) begin
        if (half) begin
            sd_wr_addr <= {sd_wr_addr[25:2], 1'b1};
            sd_wr_data <= w_lo;
            sd_wr_req  <= ~sd_wr_req;
            half       <= 1'b0;
        end
        // the FIFO comes before the RAM clear so a download is never held up
        else if (!fifo_empty && !fifo_rd) begin
            fifo_rd <= 1'b1;
            if (fifo_q[56]) begin
                // fence: every word before it is in SDRAM
                if (dirty) begin
                    clearing <= 1'b1;
                    clr_a    <= 18'd0;
                    dirty    <= 1'b0;
                end
            end
            else begin
                sd_wr_addr <= {fifo_q[55:32], 1'b0};
                sd_wr_data <= {fifo_q[23:16], fifo_q[31:24]};     // {b1, b0}
                w_lo       <= {fifo_q[7:0],   fifo_q[15:8]};      // {b3, b2}
                sd_wr_req  <= ~sd_wr_req;
                half       <= 1'b1;
                dirty      <= 1'b1;
                rom_loaded <= 1'b0;
            end
        end
        else if (clearing) begin
            sd_wr_addr <= {RAM_BASE[25:19], clr_a};
            sd_wr_data <= 16'h0000;
            sd_wr_req  <= ~sd_wr_req;
            clr_a      <= clr_a + 18'd1;
            if (&clr_a) begin
                clearing <= 1'b0;
                clr_done <= 1'b1;
            end
        end
    end

    board_reset <= rst_s[2] | ~lock_y[2] | ~rom_loaded;
end

endmodule
`default_nettype wire
