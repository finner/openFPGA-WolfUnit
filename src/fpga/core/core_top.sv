//============================================================================
//  UMK3 / Midway Wolf Unit - Analogue Pocket FIT TEST top level
//
//  PURPOSE: measure whether the Wolf Unit game hardware (Gm0rk's MiSTer core,
//  GPL-3.0) fits the Pocket's 5CEBA4F23C8 and meets 96 MHz timing. This is
//  NOT a playable core. What is real and what is a placeholder:
//    real: TMS34010 board (CPU, blitter, VRAM controller, video, palette,
//          PIC, CMOS), DCS sound (ADSP-2105), MiSTer SDRAM controller on the
//          Pocket SDRAM pins, ROM download from the bridge into SDRAM,
//          CMOS access from the bridge, pads, video and I2S output paths.
//          The DDR3 frame store (ddr_* port) is in cram0 + cram1 (PSRAM,
//          32-bit synchronous burst, fs_psram.sv).
//    removed: MiSTer framework, OSD/menu, HDMI scaler, move list, Kombat
//          Kode player, macros, finishers, fixed AI level, cheats, CRT tools.
//
//  Copyright (C) 2026 - GPL-3.0-or-later (Wolf Unit RTL by Gm0rk)
//============================================================================

`default_nettype none

module core_top (

//
// physical connections
//

///////////////////////////////////////////////////
// clock inputs 74.25mhz. not phase aligned, so treat these domains as asynchronous

input   wire            clk_74a, // mainclk1
input   wire            clk_74b, // mainclk1 

///////////////////////////////////////////////////
// cartridge interface
// switches between 3.3v and 5v mechanically
// output enable for multibit translators controlled by pic32

// GBA AD[15:8]
inout   wire    [7:0]   cart_tran_bank2,
output  wire            cart_tran_bank2_dir,

// GBA AD[7:0]
inout   wire    [7:0]   cart_tran_bank3,
output  wire            cart_tran_bank3_dir,

// GBA A[23:16]
inout   wire    [7:0]   cart_tran_bank1,
output  wire            cart_tran_bank1_dir,

// GBA [7] PHI#
// GBA [6] WR#
// GBA [5] RD#
// GBA [4] CS1#/CS#
//     [3:0] unwired
inout   wire    [7:4]   cart_tran_bank0,
output  wire            cart_tran_bank0_dir,

// GBA CS2#/RES#
inout   wire            cart_tran_pin30,
output  wire            cart_tran_pin30_dir,
// when GBC cart is inserted, this signal when low or weak will pull GBC /RES low with a special circuit
// the goal is that when unconfigured, the FPGA weak pullups won't interfere.
// thus, if GBC cart is inserted, FPGA must drive this high in order to let the level translators
// and general IO drive this pin.
output  wire            cart_pin30_pwroff_reset,

// GBA IRQ/DRQ
inout   wire            cart_tran_pin31,
output  wire            cart_tran_pin31_dir,

// infrared
input   wire            port_ir_rx,
output  wire            port_ir_tx,
output  wire            port_ir_rx_disable, 

// GBA link port
inout   wire            port_tran_si,
output  wire            port_tran_si_dir,
inout   wire            port_tran_so,
output  wire            port_tran_so_dir,
inout   wire            port_tran_sck,
output  wire            port_tran_sck_dir,
inout   wire            port_tran_sd,
output  wire            port_tran_sd_dir,
 
///////////////////////////////////////////////////
// cellular psram 0 and 1, two chips (64mbit x2 dual die per chip)

output  wire    [21:16] cram0_a,
inout   wire    [15:0]  cram0_dq,
input   wire            cram0_wait,
output  wire            cram0_clk,
output  wire            cram0_adv_n,
output  wire            cram0_cre,
output  wire            cram0_ce0_n,
output  wire            cram0_ce1_n,
output  wire            cram0_oe_n,
output  wire            cram0_we_n,
output  wire            cram0_ub_n,
output  wire            cram0_lb_n,

output  wire    [21:16] cram1_a,
inout   wire    [15:0]  cram1_dq,
input   wire            cram1_wait,
output  wire            cram1_clk,
output  wire            cram1_adv_n,
output  wire            cram1_cre,
output  wire            cram1_ce0_n,
output  wire            cram1_ce1_n,
output  wire            cram1_oe_n,
output  wire            cram1_we_n,
output  wire            cram1_ub_n,
output  wire            cram1_lb_n,

///////////////////////////////////////////////////
// sdram, 512mbit 16bit

output  wire    [12:0]  dram_a,
output  wire    [1:0]   dram_ba,
inout   wire    [15:0]  dram_dq,
output  wire    [1:0]   dram_dqm,
output  wire            dram_clk,
output  wire            dram_cke,
output  wire            dram_ras_n,
output  wire            dram_cas_n,
output  wire            dram_we_n,

///////////////////////////////////////////////////
// sram, 1mbit 16bit

output  wire    [16:0]  sram_a,
inout   wire    [15:0]  sram_dq,
output  wire            sram_oe_n,
output  wire            sram_we_n,
output  wire            sram_ub_n,
output  wire            sram_lb_n,

///////////////////////////////////////////////////
// vblank driven by dock for sync in a certain mode

input   wire            vblank,

///////////////////////////////////////////////////
// i/o to 6515D breakout usb uart

output  wire            dbg_tx,
input   wire            dbg_rx,

///////////////////////////////////////////////////
// i/o pads near jtag connector user can solder to

output  wire            user1,
input   wire            user2,

///////////////////////////////////////////////////
// RFU internal i2c bus 

inout   wire            aux_sda,
output  wire            aux_scl,

///////////////////////////////////////////////////
// RFU, do not use
output  wire            vpll_feed,


//
// logical connections
//

///////////////////////////////////////////////////
// video, audio output to scaler
output  wire    [23:0]  video_rgb,
output  wire            video_rgb_clock,
output  wire            video_rgb_clock_90,
output  wire            video_de,
output  wire            video_skip,
output  wire            video_vs,
output  wire            video_hs,
    
output  wire            audio_mclk,
input   wire            audio_adc,
output  wire            audio_dac,
output  wire            audio_lrck,

///////////////////////////////////////////////////
// bridge bus connection
// synchronous to clk_74a
output  wire            bridge_endian_little,
input   wire    [31:0]  bridge_addr,
input   wire            bridge_rd,
output  reg     [31:0]  bridge_rd_data,
input   wire            bridge_wr,
input   wire    [31:0]  bridge_wr_data,

///////////////////////////////////////////////////
// controller data
// 
// key bitmap:
//   [0]    dpad_up
//   [1]    dpad_down
//   [2]    dpad_left
//   [3]    dpad_right
//   [4]    face_a
//   [5]    face_b
//   [6]    face_x
//   [7]    face_y
//   [8]    trig_l1
//   [9]    trig_r1
//   [10]   trig_l2
//   [11]   trig_r2
//   [12]   trig_l3
//   [13]   trig_r3
//   [14]   face_select
//   [15]   face_start
//   [31:28] type
// joy values - unsigned
//   [ 7: 0] lstick_x
//   [15: 8] lstick_y
//   [23:16] rstick_x
//   [31:24] rstick_y
// trigger values - unsigned
//   [ 7: 0] ltrig
//   [15: 8] rtrig
//
input   wire    [31:0]  cont1_key,
input   wire    [31:0]  cont2_key,
input   wire    [31:0]  cont3_key,
input   wire    [31:0]  cont4_key,
input   wire    [31:0]  cont1_joy,
input   wire    [31:0]  cont2_joy,
input   wire    [31:0]  cont3_joy,
input   wire    [31:0]  cont4_joy,
input   wire    [15:0]  cont1_trig,
input   wire    [15:0]  cont2_trig,
input   wire    [15:0]  cont3_trig,
input   wire    [15:0]  cont4_trig
);

// ---------------------------------------------------------------- safe tie-offs (from the template)
assign port_ir_tx = 0;
assign port_ir_rx_disable = 1;
assign bridge_endian_little = 0;
assign cart_tran_bank3 = 8'hzz;  assign cart_tran_bank3_dir = 1'b0;
assign cart_tran_bank2 = 8'hzz;  assign cart_tran_bank2_dir = 1'b0;
assign cart_tran_bank1 = 8'hzz;  assign cart_tran_bank1_dir = 1'b0;
assign cart_tran_bank0 = 4'hf;   assign cart_tran_bank0_dir = 1'b1;
assign cart_tran_pin30 = 1'b0;   assign cart_tran_pin30_dir = 1'bz;
assign cart_pin30_pwroff_reset = 1'b0;
assign cart_tran_pin31 = 1'bz;   assign cart_tran_pin31_dir = 1'b0;
assign port_tran_so = 1'bz;  assign port_tran_so_dir = 1'b0;
assign port_tran_si = 1'bz;  assign port_tran_si_dir = 1'b0;
assign port_tran_sck = 1'bz; assign port_tran_sck_dir = 1'b0;
assign port_tran_sd = 1'bz;  assign port_tran_sd_dir = 1'b0;

assign sram_a = 'h0;  assign sram_dq = {16{1'bZ}};
assign sram_oe_n = 1; assign sram_we_n = 1; assign sram_ub_n = 1; assign sram_lb_n = 1;

assign dbg_tx = 1'bZ; assign user1 = 1'bZ; assign aux_scl = 1'bZ; assign vpll_feed = 1'bZ;

// ---------------------------------------------------------------- clocks
wire clk_sys;          // 96 MHz board clock
wire clk_vid;          // 8 MHz pixel clock (same VCO as clk_sys)
wire clk_vid_90;       // 8 MHz, 90 degrees
wire pll_core_locked;
wire pll_core_locked_s;
synch_3 s01(pll_core_locked, pll_core_locked_s, clk_74a);

mf_pllbase mp1 (
    .refclk   ( clk_74a ),
    .rst      ( 0 ),
    .outclk_0 ( clk_sys ),
    .outclk_1 ( clk_vid ),
    .outclk_2 ( clk_vid_90 ),
    .outclk_3 ( ),
    .outclk_4 ( ),
    .locked   ( pll_core_locked )
);

// ---------------------------------------------------------------- APF host/target commands
wire        reset_n;
wire [31:0] cmd_bridge_rd_data;
wire        ld_boot_done;              // ROM LOADER (agent 1): PLL locked and the SDRAM through its power-up
wire        status_boot_done  = ld_boot_done;
wire        status_setup_done = ld_boot_done;
wire        status_running    = reset_n;

wire        dataslot_requestread;      wire [15:0] dataslot_requestread_id;
wire        dataslot_requestwrite;     wire [15:0] dataslot_requestwrite_id;  wire [31:0] dataslot_requestwrite_size;
wire        dataslot_update;           wire [15:0] dataslot_update_id;        wire [31:0] dataslot_update_size;
wire        dataslot_allcomplete;
wire [31:0] rtc_epoch_seconds, rtc_date_bcd, rtc_time_bcd;  wire rtc_valid;
wire        savestate_start, savestate_load;
wire        savestate_start_ack, savestate_start_busy, savestate_start_ok, savestate_start_err;
wire        savestate_load_ack, savestate_load_busy, savestate_load_ok, savestate_load_err;
wire        osnotify_inmenu;
wire        target_dataslot_ack, target_dataslot_done;  wire [2:0] target_dataslot_err;
wire [31:0] target_buffer_param_struct, target_buffer_resp_struct;
wire  [9:0] datatable_addr;  wire datatable_wren;  wire [31:0] datatable_data, datatable_q;

core_bridge_cmd icb (
    .clk ( clk_74a ), .reset_n ( reset_n ),
    .bridge_endian_little ( bridge_endian_little ),
    .bridge_addr ( bridge_addr ), .bridge_rd ( bridge_rd ), .bridge_rd_data ( cmd_bridge_rd_data ),
    .bridge_wr ( bridge_wr ), .bridge_wr_data ( bridge_wr_data ),
    .status_boot_done ( status_boot_done ), .status_setup_done ( status_setup_done ), .status_running ( status_running ),
    .dataslot_requestread ( dataslot_requestread ), .dataslot_requestread_id ( dataslot_requestread_id ),
    .dataslot_requestread_ack ( 1'b1 ), .dataslot_requestread_ok ( 1'b1 ),
    .dataslot_requestwrite ( dataslot_requestwrite ), .dataslot_requestwrite_id ( dataslot_requestwrite_id ),
    .dataslot_requestwrite_size ( dataslot_requestwrite_size ),
    .dataslot_requestwrite_ack ( 1'b1 ), .dataslot_requestwrite_ok ( 1'b1 ),
    .dataslot_update ( dataslot_update ), .dataslot_update_id ( dataslot_update_id ), .dataslot_update_size ( dataslot_update_size ),
    .dataslot_allcomplete ( dataslot_allcomplete ),
    .rtc_epoch_seconds ( rtc_epoch_seconds ), .rtc_date_bcd ( rtc_date_bcd ), .rtc_time_bcd ( rtc_time_bcd ), .rtc_valid ( rtc_valid ),
    .savestate_supported ( 1'b0 ), .savestate_addr ( 32'd0 ), .savestate_size ( 32'd0 ), .savestate_maxloadsize ( 32'd0 ),
    .savestate_start ( savestate_start ), .savestate_start_ack ( savestate_start_ack ), .savestate_start_busy ( savestate_start_busy ),
    .savestate_start_ok ( savestate_start_ok ), .savestate_start_err ( savestate_start_err ),
    .savestate_load ( savestate_load ), .savestate_load_ack ( savestate_load_ack ), .savestate_load_busy ( savestate_load_busy ),
    .savestate_load_ok ( savestate_load_ok ), .savestate_load_err ( savestate_load_err ),
    .osnotify_inmenu ( osnotify_inmenu ),
    .target_dataslot_read ( 1'b0 ), .target_dataslot_write ( 1'b0 ),
    .target_dataslot_getfile ( 1'b0 ), .target_dataslot_openfile ( 1'b0 ),
    .target_dataslot_ack ( target_dataslot_ack ), .target_dataslot_done ( target_dataslot_done ), .target_dataslot_err ( target_dataslot_err ),
    .target_dataslot_id ( 16'd0 ), .target_dataslot_slotoffset ( 32'd0 ),
    .target_dataslot_bridgeaddr ( 32'd0 ), .target_dataslot_length ( 32'd0 ),
    .target_buffer_param_struct ( target_buffer_param_struct ), .target_buffer_resp_struct ( target_buffer_resp_struct ),
    .datatable_addr ( datatable_addr ), .datatable_wren ( datatable_wren ),
    .datatable_data ( datatable_data ), .datatable_q ( datatable_q )
);

// ---------------------------------------------------------------- bridge map (clk_74a)
//   0x00000000-0x03FFFFFF  data slot 1: game ROM file -> SDRAM (rom_loader)
//                          Trilogy graphics above file offset 0xA00000 land at SDRAM 0x2000000
//   0x10000000-0x100000FF  per-game configuration registers (rom_cfg, instance JSON memory_writes)
//   0x20000000-0x200000FF  interact settings
//   0x40000000-0x4000BFFF  data slot 2: CMOS (48 KB, nonvolatile)
//   0xF8xxxxxx             APF commands

// ==== ROM DOWNLOAD / CONFIG REGS / RESET SEQUENCING (agent 1) ====
// rom_loader: bridge ROM window -> FIFO -> sdram.sv write channel, main RAM
// clear after the download (fenced behind dataslot_allcomplete), board reset.
// rom_cfg: the per-game registers, copied into clk_sys while the board is in reset.
wire        reset;                     // the board's and DCS's reset (clk_sys, registered)
wire        rom_loaded;
wire        dl_overflow;
wire [25:1] sd_wr_addr;
wire [15:0] sd_wr_data;
wire        sd_wr_req;
wire        sd_wr_ack;
wire        soft_reset_74;             // agent 4: interact Reset (level, clk_74a; settings_regs)
wire        opt_prog_alt_74;           // agent 4: UMK3 "Spear Voice Fix" (settings_regs 0x2000001C), applied at reset
wire        wide_74;                   // rom_cfg FLAGS[3], clk_74a, before the ROM slot loads

rom_loader ldr (
    .clk_74a ( clk_74a ), .bridge_addr ( bridge_addr ), .bridge_wr ( bridge_wr ), .bridge_wr_data ( bridge_wr_data ),
    .dataslot_allcomplete ( dataslot_allcomplete ), .apf_reset_n ( reset_n ), .soft_reset_74 ( soft_reset_74 ),
    .pll_locked ( pll_core_locked ), .wide_74 ( wide_74 ), .boot_done_74 ( ld_boot_done ), .dl_overflow_74 ( dl_overflow ),
    .clk_sys ( clk_sys ),
    .sd_wr_addr ( sd_wr_addr ), .sd_wr_data ( sd_wr_data ), .sd_wr_req ( sd_wr_req ), .sd_wr_ack ( sd_wr_ack ),
    .board_reset ( reset ), .rom_loaded ( rom_loaded )
);

wire [31:0] cfg_bridge_rd_data;        // agent 4's read mux: STATUS at 0x10000080
wire        cfg_bridge_rd_hit;
wire  [2:0] cfg_game_id;               // agent 4: inputs / DIP layout per game
wire  [1:0] cfg_layout;                // 0 MK (2P, 6 buttons), 1 WWF, 2 4P, 3 3P
wire        cfg_plus;                  // UMK3 Plus
wire        cfg_wide;                  // Mortal Kombat Trilogy
wire [63:0] cfg_gfx_slots;
wire [11:0] cfg_year;
wire        cfg_io_remap, cfg_pal_ring;
wire [24:13] cfg_prog_base;
wire [15:0] cfg_dsw;                   // MAME's default DIP word (agent 4 may replace it with the interact DIPs)
wire [18:0] cfg_at_a0, cfg_at_a1, cfg_st_a;
wire [15:0] cfg_at_w0, cfg_at_w1, cfg_lvl_wa;
wire [75:0] cfg_dif_a;
wire        cfg_st_kind;
wire  [4:0] cfg_st_reg;

rom_cfg rcfg (
    .clk_74a ( clk_74a ), .bridge_addr ( bridge_addr ), .bridge_wr ( bridge_wr ), .bridge_wr_data ( bridge_wr_data ),
    .rd_data ( cfg_bridge_rd_data ), .rd_hit ( cfg_bridge_rd_hit ),
    .st_loaded_74 ( rom_loaded ), .st_overflow_74 ( dl_overflow ), .st_reset_74 ( reset ),
    .opt_prog_alt_74 ( opt_prog_alt_74 ),
    .clk_sys ( clk_sys ), .board_reset ( reset ),
    .q_game_id ( cfg_game_id ), .q_layout ( cfg_layout ), .q_pal_ring ( cfg_pal_ring ), .q_io_remap ( cfg_io_remap ),
    .q_plus ( cfg_plus ), .q_wide ( cfg_wide ), .wide_74 ( wide_74 ),
    .q_year ( cfg_year ), .q_gfx_slots ( cfg_gfx_slots ), .q_prog_base ( cfg_prog_base ),
    .q_dsw ( cfg_dsw ), .q_at_a0 ( cfg_at_a0 ), .q_at_w0 ( cfg_at_w0 ), .q_at_a1 ( cfg_at_a1 ), .q_at_w1 ( cfg_at_w1 ),
    .q_dif_a ( cfg_dif_a ), .q_st_a ( cfg_st_a ), .q_st_kind ( cfg_st_kind ), .q_st_reg ( cfg_st_reg ),
    .q_lvl_wa ( cfg_lvl_wa )
);
// ==== end ROM DOWNLOAD / CONFIG REGS / RESET SEQUENCING (agent 1) ====

// ==== PADS / INTERACT / CMOS / BRIDGE READ MUX (agent 4) ====
// Interface of every bridge block for the read mux: rd_data[31:0] is the word
// for the address of the last bridge_rd strobe, registered at that strobe (or
// a few clocks later, before the host's next transaction: KB-008), and rd_hit
// is 1 when that strobe's address was in the block's range. Blocks: CMOS
// (0x4xxxxxxx), interact settings (0x200000xx), per-game config (0x100000xx,
// agent 1: cfg_bridge_rd_data / cfg_bridge_rd_hit), APF commands (0xF8xxxxxx).

// ---- interact settings (0x20000000)
wire [31:0] set_rd_data;
wire        set_rd_hit;
wire [15:0] set_dsw;
wire        set_test_sw, set_swap, set_svc_sw, set_tilt_sw, set_pause_menu;
wire  [1:0] set_scaler_slot;          // Screen Shape -> agent 3's scaler_slot
reg         menu_a, menu;
always @(posedge clk_sys) begin menu_a <= osnotify_inmenu; menu <= menu_a; end
wire        board_pause = menu & set_pause_menu;   // Pause in Menu option

settings_regs isettings
(
    .clk_74a ( clk_74a ), .bridge_addr ( bridge_addr ), .bridge_rd ( bridge_rd ),
    .bridge_wr ( bridge_wr ), .bridge_wr_data ( bridge_wr_data ),
    .rd_data ( set_rd_data ), .rd_hit ( set_rd_hit ),
    .soft_reset_74 ( soft_reset_74 ), .prog_alt_74 ( opt_prog_alt_74 ),   // into agent 1's rom_loader / rom_cfg
    .clk_sys ( clk_sys ), .dsw_default ( cfg_dsw ), .run_en ( ~board_pause & ~reset ),
    .dsw ( set_dsw ), .test_sw ( set_test_sw ), .swap ( set_swap ),
    .scaler_slot ( set_scaler_slot ), .pause_in_menu ( set_pause_menu ),
    .svc_sw ( set_svc_sw ), .tilt_sw ( set_tilt_sw )
);

// ---- pads (Pocket active-high -> board active-low; button table in pad_map.sv)
wire [15:0] pad_in0_n, pad_in1_n, pad_in2_n;

pad_map ipads
(
    .clk ( clk_sys ),
    .cont1_key ( cont1_key ), .cont2_key ( cont2_key ), .cont3_key ( cont3_key ), .cont4_key ( cont4_key ),
    .layout ( cfg_layout ), .swap ( set_swap ),
    .test_sw ( set_test_sw ), .svc_sw ( set_svc_sw ), .tilt_sw ( set_tilt_sw ),
    .in0_n ( pad_in0_n ), .in1_n ( pad_in1_n ), .in2_n ( pad_in2_n )
);

// ---- CMOS save (data slot id 2, bridge 0x40000000, 0xC000 bytes)
wire [31:0] cmos_rd_data;
wire        cmos_rd_hit;
wire [14:0] nv_addr;  wire nv_we;  wire [15:0] nv_din;
wire [15:0] nv_dout;
wire        cmos_busy;                // clk_sys; a bridge CMOS access in flight (informational)

cmos_save #( .SLOT_ID ( 16'd2 ), .SIZE ( 32'h0000C000 ), .FALLBACK_POS ( 5'd2 ) ) icmos
(
    .clk_74a ( clk_74a ), .bridge_addr ( bridge_addr ), .bridge_rd ( bridge_rd ),
    .bridge_wr ( bridge_wr ), .bridge_wr_data ( bridge_wr_data ),
    .rd_data ( cmos_rd_data ), .rd_hit ( cmos_rd_hit ),
    .dataslot_allcomplete ( dataslot_allcomplete ),
    .datatable_addr ( datatable_addr ), .datatable_wren ( datatable_wren ),
    .datatable_data ( datatable_data ), .datatable_q ( datatable_q ),
    .clk_sys ( clk_sys ), .nv_addr ( nv_addr ), .nv_we ( nv_we ), .nv_din ( nv_din ), .nv_dout ( nv_dout ),
    .busy ( cmos_busy )
);

// ---- bridge_rd_data mux (clk_74a, registered; the host samples it >= 4 clocks
// into the next transaction)
reg         cmd_rd_hit  = 1'b0;
always @(posedge clk_74a) begin
    if (bridge_rd) cmd_rd_hit <= (bridge_addr[31:24] == 8'hF8);
    bridge_rd_data <= (cmos_rd_hit ? cmos_rd_data : 32'h0)
                    | (set_rd_hit  ? set_rd_data  : 32'h0)
                    | (cfg_bridge_rd_hit ? cfg_bridge_rd_data : 32'h0)
                    | (cmd_rd_hit  ? cmd_bridge_rd_data : 32'h0);
end
// ==== end agent 4 ====

// ---------------------------------------------------------------- board
wire        snd_wr, snd_rd, snd_reset;
wire  [7:0] snd_wdata, snd_rdata;
wire [15:0] snd_ctrl;

wire [25:1] cpu_sd_addr;  wire cpu_sd_req, cpu_sd_ack, cpu_sd_we;  wire [63:0] cpu_sd_data;  wire [15:0] cpu_sd_din;
wire [25:3] dma_sd_addr;  wire dma_sd_req, dma_sd_ack;  wire [63:0] dma_sd_data;
wire [24:3] snd_sd_addr;  wire snd_sd_req, snd_sd_ack;  wire [63:0] snd_sd_data;

wire        ddr_busy, ddr_dout_ready, ddr_rd, ddr_we;
wire  [7:0] ddr_burstcnt, ddr_be;
wire [28:0] ddr_addr;
wire [63:0] ddr_dout, ddr_din;

wire        ce_pix, vid_hs, vid_vs, vid_hb, vid_vb;
wire  [7:0] vid_r, vid_g, vid_b;

midway_wunit board
(
    .clk ( clk_sys ), .reset ( reset ), .pause ( board_pause ),

    .gfx_slots ( cfg_gfx_slots ), .year ( cfg_year ), .io_remap ( cfg_io_remap ),
    .pal_ring ( cfg_pal_ring ), .prog_base ( cfg_prog_base ), .wide_rom ( cfg_wide ),
    .pt_en ( 1'b0 ), .pt_wa ( 19'd0 ),
    .lvl_on ( 1'b0 ), .lvl_val ( 4'd0 ), .lvl_wa ( cfg_lvl_wa ),
    .dif_en ( 1'b0 ), .dif_val ( 4'd0 ), .dif_a ( cfg_dif_a ),
    .st_en ( 1'b0 ), .st_umk3 ( cfg_game_id == 3'd1 ), .st_a ( cfg_st_a ), .st_kind ( cfg_st_kind ), .st_reg ( cfg_st_reg ),
    .ch_en ( 1'b0 ), .ch_clr ( 1'b0 ), .ch_dl ( 1'b0 ), .ch_wr ( 1'b0 ), .ch_wi ( 26'd0 ), .ch_wd ( 16'd0 ),
    .ch_ovf ( ), .ch_units ( ),
    .at_en ( 1'b0 ), .at_a0 ( cfg_at_a0 ), .at_w0 ( cfg_at_w0 ), .at_a1 ( cfg_at_a1 ), .at_w1 ( cfg_at_w1 ),
    .vtiming ( 1'b0 ), .frame_native ( ),

    .in0 ( pad_in0_n ), .in1 ( pad_in1_n ), .dsw ( set_dsw ), .in2 ( pad_in2_n ),   // agent 4

    .snd_wr ( snd_wr ), .snd_wdata ( snd_wdata ), .snd_rd ( snd_rd ), .snd_rdata ( snd_rdata ),
    .snd_ctrl ( snd_ctrl ), .snd_reset ( snd_reset ),

    .cpu_sd_addr ( cpu_sd_addr ), .cpu_sd_req ( cpu_sd_req ), .cpu_sd_ack ( cpu_sd_ack ),
    .cpu_sd_data ( cpu_sd_data ), .cpu_sd_we ( cpu_sd_we ), .cpu_sd_din ( cpu_sd_din ),
    .dma_sd_addr ( dma_sd_addr ), .dma_sd_req ( dma_sd_req ), .dma_sd_ack ( dma_sd_ack ), .dma_sd_data ( dma_sd_data ),

    .ddr_busy ( ddr_busy ), .ddr_burstcnt ( ddr_burstcnt ), .ddr_addr ( ddr_addr ), .ddr_dout ( ddr_dout ),
    .ddr_dout_ready ( ddr_dout_ready ), .ddr_rd ( ddr_rd ), .ddr_din ( ddr_din ), .ddr_be ( ddr_be ), .ddr_we ( ddr_we ),

    .nv_addr ( nv_addr ), .nv_we ( nv_we ), .nv_din ( nv_din ), .nv_dout ( nv_dout ), .cmos_write ( ),

    .ram_wr ( ), .ram_wa ( ), .ram_wd ( ),

    .ce_pix ( ce_pix ), .vid_r ( vid_r ), .vid_g ( vid_g ), .vid_b ( vid_b ),
    .vid_hs ( vid_hs ), .vid_vs ( vid_vs ), .vid_hb ( vid_hb ), .vid_vb ( vid_vb ),
    .dbg_pc ( ), .dbg_retire ( )
);

// ---------------------------------------------------------------- frame store: cram0 + cram1 PSRAM
// wunit_vram's 64-bit DDRAM port on both PSRAMs run as one 32-bit bus in
// synchronous burst mode at clk_sys (see fs_psram.sv). Both chips share all
// timing; CLK is clk_sys inverted through a DDIO (as dram_clk), held low until
// the BCR has been written.
wire  [5:0] ps_a;
wire [31:0] ps_dq_o;
wire        ps_dq_oe, ps_adv_n, ps_ce_n, ps_oe_n, ps_we_n, ps_cre, ps_clk_en;
wire  [1:0] ps_ub_n, ps_lb_n;

fs_psram fs
(
    .clk ( clk_sys ), .init ( ~pll_core_locked ),
    .ddr_busy ( ddr_busy ), .ddr_burstcnt ( ddr_burstcnt ), .ddr_addr ( ddr_addr ), .ddr_dout ( ddr_dout ),
    .ddr_dout_ready ( ddr_dout_ready ), .ddr_rd ( ddr_rd ), .ddr_din ( ddr_din ), .ddr_be ( ddr_be ), .ddr_we ( ddr_we ),
    .ps_a ( ps_a ), .ps_dq_o ( ps_dq_o ), .ps_dq_oe ( ps_dq_oe ), .ps_dq_i ( {cram1_dq, cram0_dq} ),
    .ps_adv_n ( ps_adv_n ), .ps_ce_n ( ps_ce_n ), .ps_oe_n ( ps_oe_n ), .ps_we_n ( ps_we_n ), .ps_cre ( ps_cre ),
    .ps_ub_n ( ps_ub_n ), .ps_lb_n ( ps_lb_n ), .ps_clk_en ( ps_clk_en )
);

altddio_out
#(
    .extend_oe_disable ( "OFF" ), .intended_device_family ( "Cyclone V" ), .invert_output ( "OFF" ),
    .lpm_hint ( "UNUSED" ), .lpm_type ( "altddio_out" ), .oe_reg ( "UNREGISTERED" ), .power_up_high ( "OFF" ),
    .width ( 2 )
)
cramclk_ddr
(
    .datain_h ( 2'b00 ), .datain_l ( {2{ps_clk_en}} ), .outclock ( clk_sys ), .dataout ( {cram1_clk, cram0_clk} ),
    .aclr ( 1'b0 ), .aset ( 1'b0 ), .oe ( 1'b1 ), .outclocken ( 1'b1 ), .sclr ( 1'b0 ), .sset ( 1'b0 )
);

assign cram0_a     = ps_a;                  assign cram1_a     = ps_a;
assign cram0_dq    = ps_dq_oe ? ps_dq_o[15:0]  : 16'hZZZZ;
assign cram1_dq    = ps_dq_oe ? ps_dq_o[31:16] : 16'hZZZZ;
assign cram0_adv_n = ps_adv_n;              assign cram1_adv_n = ps_adv_n;
assign cram0_cre   = ps_cre;                assign cram1_cre   = ps_cre;
assign cram0_ce0_n = ps_ce_n;               assign cram1_ce0_n = ps_ce_n;
assign cram0_ce1_n = 1'b1;                  assign cram1_ce1_n = 1'b1;
assign cram0_oe_n  = ps_oe_n;               assign cram1_oe_n  = ps_oe_n;
assign cram0_we_n  = ps_we_n;               assign cram1_we_n  = ps_we_n;
assign cram0_ub_n  = ps_ub_n[0];            assign cram1_ub_n  = ps_ub_n[1];
assign cram0_lb_n  = ps_lb_n[0];            assign cram1_lb_n  = ps_lb_n[1];

// ---------------------------------------------------------------- sound
wire [15:0] snd_sample;
wire        snd_strobe;     // agent 3: DCS word strobe for audio_out
dcs_audio sound
(
    .clk ( clk_sys ), .reset ( reset ), .dcs_reset ( snd_reset ), .wide ( cfg_wide ),
    .host_wr ( snd_wr ), .host_data ( snd_wdata ), .host_rd ( snd_rd ), .host_q ( snd_rdata ), .control ( snd_ctrl ),
    .rom_addr ( snd_sd_addr ), .rom_req ( snd_sd_req ), .rom_ack ( snd_sd_ack ), .rom_data ( snd_sd_data ),
    .sample ( snd_sample ), .sample_strobe ( snd_strobe ),
    .dbg_pc ( ), .dbg_op ( ), .dbg_retire ( ), .dbg_irq ( ), .dbg_wr ( ), .dbg_waddr ( ), .dbg_wdata ( )
);

// ==== SDRAM (agent 5) ====
// MiSTer controller (wolf/sdram.sv) on the Pocket's AS4C32M16MSA-6 (1.8 V mobile
// SDR, CL3 at 96 MHz): dram_clk = clk_sys inverted through a DDIO, pin
// registers in the I/O cells (ap_core.qsf), timing in core_constraints.sdc.
wire sdram_ncs;
sdram sdram
(
    .init ( ~pll_core_locked ), .clk ( clk_sys ),
    .SDRAM_DQ ( dram_dq ), .SDRAM_A ( dram_a ),
    .SDRAM_DQML ( dram_dqm[0] ), .SDRAM_DQMH ( dram_dqm[1] ), .SDRAM_BA ( dram_ba ),
    .SDRAM_nCS ( sdram_ncs ), .SDRAM_nWE ( dram_we_n ), .SDRAM_nRAS ( dram_ras_n ), .SDRAM_nCAS ( dram_cas_n ),
    .SDRAM_CKE ( dram_cke ), .SDRAM_CLK ( dram_clk ),

    .ch0_addr ( snd_sd_addr ), .ch0_req ( snd_sd_req ), .ch0_ack ( snd_sd_ack ), .ch0_dout ( snd_sd_data ),
    .ch1_addr ( cpu_sd_addr ), .ch1_req ( cpu_sd_req ), .ch1_ack ( cpu_sd_ack ), .ch1_dout ( cpu_sd_data ),
    .ch1_we ( cpu_sd_we ), .ch1_din ( cpu_sd_din ), .ch1_be ( 2'b11 ),
    .ch2_addr ( dma_sd_addr ), .ch2_req ( dma_sd_req ), .ch2_ack ( dma_sd_ack ), .ch2_dout ( dma_sd_data ),
    .ch3_addr ( 22'd0 ), .ch3_req ( 1'b0 ), .ch3_ack ( ), .ch3_dout ( ),
    .wr_addr ( sd_wr_addr ), .wr_data ( sd_wr_data ), .wr_be ( 2'b11 ), .wr_req ( sd_wr_req ), .wr_ack ( sd_wr_ack )
);

// ==== VIDEO + AUDIO OUTPUT (agent 3) ====
// Board video: 400x254 active, 506x289 total at 8 MHz (54.71 Hz); see video_out.sv
// for the clk_sys -> clk_vid handoff and the Pocket sync rules.
// scaler_slot: the video.json scaler mode (Screen Shape setting, interact
// register 0x20000010 bits [1:0], decoded by agent 4); 0 until wired.
wire [2:0] scaler_slot = {1'b0, set_scaler_slot};   // agent 4: interact Screen Shape (0x20000010)

video_out vout
(
    .clk_sys ( clk_sys ), .clk_vid ( clk_vid ),
    .vid_r ( vid_r ), .vid_g ( vid_g ), .vid_b ( vid_b ),
    .vid_hs ( vid_hs ), .vid_vs ( vid_vs ), .vid_hb ( vid_hb ), .vid_vb ( vid_vb ),
    .video_rgb ( video_rgb ), .video_de ( video_de ), .video_hs ( video_hs ), .video_vs ( video_vs ),
    .video_skip ( video_skip ),
    .scaler_slot ( scaler_slot )
);
assign video_rgb_clock    = clk_vid;
assign video_rgb_clock_90 = clk_vid_90;

// DCS sound (31250 Hz words in clk_sys) -> 48 kHz I2S, MCLK/LRCK/DAC from clk_74a
audio_out aout
(
    .clk_sys ( clk_sys ), .clk_74a ( clk_74a ),
    .sample ( snd_sample ), .sample_strobe ( snd_strobe ),
    .audio_mclk ( audio_mclk ), .audio_lrck ( audio_lrck ), .audio_dac ( audio_dac )
);
// ==== end VIDEO + AUDIO OUTPUT (agent 3) ====

endmodule
`default_nettype wire
