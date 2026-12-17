//============================================================================
//  Wolf Unit - interact.json settings block (bridge 0x20000000-0x200000FF)
//
//  Register map (32-bit words, clk_74a). Every non-action register reads
//  back what was written; actions and unlisted offsets read 0.
//    0x20000000  RESET       W: bit0=1 -> reset the game (soft_reset_74 held
//                            ~0.9 ms; agent 1's rom_loader ORs it into the
//                            board reset). "action", value 1.
//    0x20000004  SERVICE     RW bit0: Test / Service Menu switch held closed
//                            (IN2 bit 4). "check".
//    0x20000008  SVC_CREDIT  W: bit0=1 -> Service Credit switch (IN2 bit 6)
//                            held ~150 ms (~8 frames) of running time. "action".
//    0x2000000C  TILT        W: bit0=1 -> Slam Tilt switch (IN2 bit 3), held
//                            like SVC_CREDIT. Reserved in the menus.
//    0x20000010  SCREEN      RW [1:0]: Screen Shape = video scaler slot 0-2.
//    0x20000014  PAUSE_MENU  RW bit0: pause the game while the Pocket menu is
//                            open. Power-up value 1.
//    0x20000018  SWAP        RW bit0: swap players 1 and 2.
//    0x2000001C  PROG_ALT    RW bit0: UMK3 "Spear Voice Fix" (patched program
//                            copy, agent 1's opt_prog_alt_74); applied at the
//                            next reset.
//    0x20000020-0x2000003C  DSW_X0..X7  RW [15:0]: eight DIP XOR words.
//                            Board DSW = cfg_dsw (per-game MAME default) ^
//                            X0 ^ ... ^ X7; all 0 = MAME defaults.
//
//  Level settings cross to clk_sys as one bus with a continuous request /
//  acknowledge handshake (held stable while crossing; KB-009). Action
//  pulses cross as toggles.
//
//  Bridge reads follow the Pocket's buffered read (KB-008): the word for the
//  address of a bridge_rd strobe is registered at that strobe; rd_hit marks
//  that the strobe hit this block. core_top ORs (rd_hit ? rd_data : 0).
//============================================================================

`default_nettype none

module settings_regs
(
    // bridge (clk_74a)
    input  wire        clk_74a,
    input  wire [31:0] bridge_addr,
    input  wire        bridge_rd,
    input  wire        bridge_wr,
    input  wire [31:0] bridge_wr_data,
    output reg  [31:0] rd_data,
    output reg         rd_hit,
    output reg         soft_reset_74,   // clk_74a level
    output wire        prog_alt_74,     // clk_74a level

    // board side (clk_sys)
    input  wire        clk_sys,
    input  wire [15:0] dsw_default,     // clk_sys: per-game MAME default DIP word
    input  wire        run_en,          // game running (not paused): times the held switches
    output reg  [15:0] dsw,             // to midway_wunit dsw (registered)
    output reg         test_sw,
    output reg         swap,
    output reg   [1:0] scaler_slot,     // Screen Shape (quasi-static)
    output reg         pause_in_menu,
    output wire        svc_sw,
    output wire        tilt_sw
);

// ------------------------------------------------------------ clk_74a registers
reg        r_service = 1'b0;
reg        r_swap    = 1'b0;
reg  [1:0] r_screen  = 2'd0;
reg        r_pmenu   = 1'b1;
reg        r_alt     = 1'b0;
reg [15:0] r_x [0:7];
reg        t_svc = 1'b0, t_tilt = 1'b0;    // pulse toggles
reg [15:0] rst_cnt = 16'd0;
integer    xi;
initial for (xi = 0; xi < 8; xi = xi + 1) r_x[xi] = 16'h0000;

reg [15:0] x_all = 16'h0000;               // X0 ^ ... ^ X7, registered
always @(posedge clk_74a) x_all <= r_x[0] ^ r_x[1] ^ r_x[2] ^ r_x[3] ^ r_x[4] ^ r_x[5] ^ r_x[6] ^ r_x[7];

assign prog_alt_74 = r_alt;
wire   sel = (bridge_addr[31:8] == 24'h200000);

initial begin rd_hit = 1'b0; rd_data = 32'd0; soft_reset_74 = 1'b0; end

always @(posedge clk_74a) begin
    if (rst_cnt != 16'd0) rst_cnt <= rst_cnt - 16'd1;
    soft_reset_74 <= (rst_cnt != 16'd0);

    if (bridge_wr && sel) begin
        case (bridge_addr[7:2])
            6'd0: if (bridge_wr_data[0]) rst_cnt <= 16'hFFFF;
            6'd1: r_service <= bridge_wr_data[0];
            6'd2: if (bridge_wr_data[0]) t_svc  <= ~t_svc;
            6'd3: if (bridge_wr_data[0]) t_tilt <= ~t_tilt;
            6'd4: r_screen  <= bridge_wr_data[1:0];
            6'd5: r_pmenu   <= bridge_wr_data[0];
            6'd6: r_swap    <= bridge_wr_data[0];
            6'd7: r_alt     <= bridge_wr_data[0];
            6'd8, 6'd9, 6'd10, 6'd11, 6'd12, 6'd13, 6'd14, 6'd15:
                  r_x[bridge_addr[4:2]] <= bridge_wr_data[15:0];
            default: ;
        endcase
    end
    if (bridge_rd) begin
        rd_hit <= sel;
        case (bridge_addr[7:2])
            6'd1:    rd_data <= {31'd0, r_service};
            6'd4:    rd_data <= {30'd0, r_screen};
            6'd5:    rd_data <= {31'd0, r_pmenu};
            6'd6:    rd_data <= {31'd0, r_swap};
            6'd7:    rd_data <= {31'd0, r_alt};
            6'd8, 6'd9, 6'd10, 6'd11, 6'd12, 6'd13, 6'd14, 6'd15:
                     rd_data <= {16'd0, r_x[bridge_addr[4:2]]};
            default: rd_data <= 32'd0;
        endcase
    end
end

// ------------------------------------------------------------ level bus: clk_74a -> clk_sys
localparam BW = 21;
reg  [BW-1:0] b_hold = {BW{1'b0}};
reg           b_req  = 1'b0;
reg     [2:0] b_ack_s = 3'd0;               // ack synchronizer (74a)
reg           b_ack  = 1'b0;                // sys side
reg     [2:0] b_req_s = 3'd0;               // req synchronizer (sys)
reg    [15:0] x_sys = 16'h0000;

always @(posedge clk_74a) begin
    b_ack_s <= {b_ack_s[1:0], b_ack};
    if (b_ack_s[2] == b_req) begin          // previous transfer acknowledged
        b_hold <= {x_all, r_screen, r_pmenu, r_swap, r_service};
        b_req  <= ~b_req;
    end
end

initial begin dsw = 16'hFFFF; scaler_slot = 2'd0; pause_in_menu = 1'b1; swap = 1'b0; test_sw = 1'b0; end
always @(posedge clk_sys) begin
    b_req_s <= {b_req_s[1:0], b_req};
    if (b_req_s[2] != b_ack) begin
        {x_sys, scaler_slot, pause_in_menu, swap, test_sw} <= b_hold;   // stable until acknowledged
        b_ack <= ~b_ack;
    end
    dsw <= dsw_default ^ x_sys;
end

// ------------------------------------------------------------ pulses: clk_74a -> clk_sys
reg [2:0] p_svc_s = 3'd0, p_tilt_s = 3'd0;
always @(posedge clk_sys) begin
    p_svc_s  <= {p_svc_s[1:0],  t_svc};
    p_tilt_s <= {p_tilt_s[1:0], t_tilt};
end
wire go_svc  = p_svc_s[2]  ^ p_svc_s[1];
wire go_tilt = p_tilt_s[2] ^ p_tilt_s[1];

// held switches: 110 ticks of 2^17 running clk_sys cycles (~150 ms)
reg [16:0] tick_div = 17'd0;
reg        tick = 1'b0;
always @(posedge clk_sys) begin
    tick <= 1'b0;
    if (run_en) begin
        tick_div <= tick_div + 17'd1;
        tick     <= (tick_div == 17'h1FFFF);
    end
end

reg [6:0] svc_cnt = 7'd0, tilt_cnt = 7'd0;
always @(posedge clk_sys) begin
    if (go_svc)                      svc_cnt  <= 7'd110;
    else if (tick && svc_cnt != 0)   svc_cnt  <= svc_cnt - 7'd1;
    if (go_tilt)                     tilt_cnt <= 7'd110;
    else if (tick && tilt_cnt != 0)  tilt_cnt <= tilt_cnt - 7'd1;
end
assign svc_sw  = (svc_cnt  != 7'd0);
assign tilt_sw = (tilt_cnt != 7'd0);

endmodule
`default_nettype wire
