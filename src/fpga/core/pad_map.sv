//============================================================================
//  Wolf Unit - Pocket controllers to the board's input ports
//
//  The board reads four 16-bit ports (midway_wunit in0/in1/dsw/in2, active
//  low). Their layout follows MAME's midwunit.cpp input ports; four layouts
//  cover the seven games (the same split as the MiSTer core's cfg_layout):
//
//    layout 0  MK     (MK3, UMK3)       6 buttons, 2 players
//    layout 1  WWF    (WWF Wrestlemania) 5 buttons, 2 players
//    layout 2  4P     (Open Ice, NBA Hangtime, Maximum Hangtime) 3 buttons, 4 players
//    layout 3  RAMPAGE (Rampage World Tour) 3 buttons, 3 players
//
//  Pocket key bits (cont*_key): 0 up, 1 down, 2 left, 3 right, 4 A, 5 B,
//  6 X, 7 Y, 8 L1, 9 R1, 10 L2, 11 R2, 12 L3, 13 R3, 14 select, 15 start,
//  [31:28] type (1 Pocket, 2/3 dock pad, 4 keyboard, 5 mouse).
//
//  Button table (Pocket button -> game button):
//    MK:      Y High Punch, B Low Punch, X High Kick, A Low Kick, R1 Block, L1 Run
//    WWF:     Y Punch, R1 Defense, X Power Punch, B Kick, A Power Kick
//    4P:      B Shoot / Block, A Pass / Steal, R1 Turbo
//    RAMPAGE: B Jump, Y Punch, X Kick
//    all:     Start = Start, Select = Coin, D-pad = joystick
//
//  Port bits (active high here, inverted at the output):
//    IN0  [3:0] P1 U D L R, [6:4] P1 buttons, [11:8] P2 U D L R, [14:12] P2 buttons
//         MK: 4 HP, 5 Block, 6 HK.  WWF: 4 Punch, 5 Defense, 6 Power Punch.
//         4P / Rampage: 4 Shoot|Punch, 5 Pass|Kick, 6 Turbo|Jump
//    IN1  MK: 0 LP, 1 LK, 2 Run (P1), 4 LP, 5 LK, 6 Run (P2)
//         WWF: 0 Kick, 1 Power Kick (P1), 4, 5 (P2)
//         4P / Rampage: P3 as IN0's P1 byte, P4 (4P only) as IN0's P2 byte
//    IN2  0 Coin1, 1 Coin2, 2 Start1, 3 Tilt, 4 Test, 5 Start2, 6 Service,
//         7 Coin3, 8 Coin4, 9 Start3, 10 Start4 (11-15 volume/door/bill: idle)
//
//  cont*_key arrive in clk_74a; each bit is an independent switch, so a two
//  flop synchronizer per bit is enough (no bus coherence is needed between
//  buttons). Outputs are registered in clk_sys.
//============================================================================

`default_nettype none

module pad_map
(
    input  wire        clk,            // clk_sys
    input  wire [31:0] cont1_key,      // clk_74a domain
    input  wire [31:0] cont2_key,
    input  wire [31:0] cont3_key,
    input  wire [31:0] cont4_key,

    input  wire  [1:0] layout,         // clk_sys domain (static per game)
    input  wire        swap,           // swap players 1 and 2 (interact)
    input  wire        test_sw,        // service menu switch (interact)
    input  wire        svc_sw,         // service credit switch (interact, held)
    input  wire        tilt_sw,        // slam tilt switch (interact, held)

    output reg  [15:0] in0_n,          // to midway_wunit in0 (active low)
    output reg  [15:0] in1_n,          // to midway_wunit in1
    output reg  [15:0] in2_n           // to midway_wunit in2
);

localparam [1:0] L_MK = 2'd0, L_WWF = 2'd1, L_4P = 2'd2, L_RW = 2'd3;

// ---- synchronize (two flops per bit); P3 / P4 only from game pads
// (cont3/cont4 carry a keyboard or a mouse when type is 4 or 5)
(* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
reg [15:0] s1_a, s2_a, s3_a, s4_a;
reg [15:0] s1, s2, s3, s4;
wire pad3 = (cont3_key[31:28] >= 4'd1) && (cont3_key[31:28] <= 4'd3);
wire pad4 = (cont4_key[31:28] >= 4'd1) && (cont4_key[31:28] <= 4'd3);
always @(posedge clk) begin
    s1_a <= cont1_key[15:0];            s1 <= s1_a;
    s2_a <= cont2_key[15:0];            s2 <= s2_a;
    s3_a <= pad3 ? cont3_key[15:0] : 16'h0;  s3 <= s3_a;
    s4_a <= pad4 ? cont4_key[15:0] : 16'h0;  s4 <= s4_a;
end

wire [15:0] p1 = swap ? s2 : s1;
wire [15:0] p2 = swap ? s1 : s2;
wire [15:0] p3 = s3;
wire [15:0] p4 = s4;

// Pocket key bit numbers
localparam K_A = 4, K_B = 5, K_X = 6, K_Y = 7, K_L1 = 8, K_R1 = 9, K_SEL = 14, K_START = 15;

// IN0-style byte: {0, b6, b5, b4, R, L, D, U} (Pocket and MAME both order U D L R from bit 0)
function automatic [7:0] byte0(input [15:0] k, input [1:0] lay);
    case (lay)
        L_MK:    byte0 = {1'b0, k[K_X],  k[K_R1], k[K_Y], k[3:0]};   // HK, Block, HP
        L_WWF:   byte0 = {1'b0, k[K_X],  k[K_R1], k[K_Y], k[3:0]};   // Power Punch, Defense, Punch
        L_4P:    byte0 = {1'b0, k[K_R1], k[K_A],  k[K_B], k[3:0]};   // Turbo, Pass, Shoot
        default: byte0 = {1'b0, k[K_B],  k[K_X],  k[K_Y], k[3:0]};   // Jump, Kick, Punch
    endcase
endfunction

// IN1 nibble of the fighting games: {0, b2, b1, b0}
function automatic [3:0] nib1(input [15:0] k, input [1:0] lay);
    case (lay)
        L_MK:    nib1 = {1'b0, k[K_L1], k[K_A], k[K_B]};             // Run, LK, LP
        L_WWF:   nib1 = {2'b00, k[K_A], k[K_B]};                     // Power Kick, Kick
        default: nib1 = 4'h0;
    endcase
endfunction

reg [15:0] in0, in1, in2;
always @(*) begin
    in0 = {byte0(p2, layout), byte0(p1, layout)};
    case (layout)
        L_MK, L_WWF: in1 = {8'h00, nib1(p2, layout), nib1(p1, layout)};
        L_4P:        in1 = {byte0(p4, layout), byte0(p3, layout)};
        default:     in1 = {8'h00, byte0(p3, layout)};
    endcase

    in2 = 16'h0000;
    in2[0]  = p1[K_SEL];     // coin 1
    in2[1]  = p2[K_SEL];     // coin 2
    in2[2]  = p1[K_START];   // start 1
    in2[3]  = tilt_sw;       // slam tilt
    in2[4]  = test_sw;       // test (service menu)
    in2[5]  = p2[K_START];   // start 2
    in2[6]  = svc_sw;        // service credit
    if (layout == L_4P || layout == L_RW) begin
        in2[7]  = p3[K_SEL];     // coin 3
        in2[9]  = p3[K_START];   // start 3
    end
    if (layout == L_4P) begin
        in2[8]  = p4[K_SEL];     // coin 4
        in2[10] = p4[K_START];   // start 4
    end
end

always @(posedge clk) begin
    in0_n <= ~in0;
    in1_n <= ~in1;
    in2_n <= ~in2;
end

endmodule
`default_nettype wire
