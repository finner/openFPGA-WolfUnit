//============================================================================
//  video_out - Wolf Unit board video (clk_sys + ce_pix) to the Pocket scaler
//  (clk_vid)
//
//  The board (wunit_video) changes r/g/b/hs/vs/hb/vb on its pixel strobe
//  ce_pix, a fixed 1-in-12 enable of the 96 MHz clk_sys (midway_wunit: phase
//  counter ph 0..23, ce_pix at ph 0 and 12, never reset). clk_vid is
//  clk_sys / 12 from the same PLL VCO, so one board pixel lasts exactly one
//  clk_vid period, but WHERE in the 12-clock pixel the clk_vid edge falls is
//  not fixed: ph starts counting when clk_sys starts, independently of the
//  PLL's output counter for clk_vid, and on a fractional PLL the static
//  phase between outputs can differ from the Quartus model (Cyclone V errata;
//  KB-149). So the board's outputs are not sampled directly by clk_vid.
//
//  Handoff (clk_sys -> clk_vid):
//    - clk_vid toggles vtog; clk_sys synchronises it (3 flops) and keeps a
//      mod-12 counter vph locked to it: the cycle where the synchronised
//      toggle edge shows has vph = 2 (a +-1 deadband absorbs synchroniser
//      dither, so after the first edge the counter never moves again).
//    - at vph = 5 clk_sys copies the board's current pixel into vo_hold_*.
//      vo_hold_* therefore changes 5 to 7 clk_sys cycles (52-73 ns) after a
//      clk_vid rising edge, i.e. at least 5 cycles before the next one.
//    - clk_vid samples vo_hold_* into vo_cap_*: a window of +-52 ns either
//      side of the edge, whatever the PLL's real phase. The SDC states it as
//      a multicycle (setup 5 / hold 4, -start) from vo_hold_* to vo_cap_*.
//  The board makes exactly one pixel per 12 clk_sys and the copy is taken
//  once per 12 clk_sys at a fixed phase, so no pixel is lost or repeated.
//
//  Pocket side (clk_vid, all outputs registered):
//    - video_de  = active pixel (board hblank and vblank both low)
//    - video_rgb = pixel while DE; in the clock right after DE falls the
//                  end-of-line word: [2:0] = 0 (set scaler slot), [23:13] =
//                  scaler_slot (effective next frame); 0 everywhere else
//                  (frame feature word during VS = 0)
//    - video_hs  = one-cycle pulse HS_DLY clocks after the board's hsync
//                  rises (the board's hsync sits inside hblank)
//    - video_vs  = one-cycle pulse at the board's first hsync rise at or
//                  after its vsync rises: always exactly HS_DLY clocks
//                  before an HS pulse (>= 3 required), never inside DE
//    - video_skip = 0
//
//  Copyright (C) 2026 - GPL-3.0-or-later
//============================================================================

`default_nettype none

module video_out
#(
    parameter [3:0] HS_DLY = 4'd4        // clk_vid cycles from VS to the HS that follows
)
(
    input  wire        clk_sys,
    input  wire        clk_vid,

    // board video (clk_sys domain, changes on the board's ce_pix)
    input  wire  [7:0] vid_r,
    input  wire  [7:0] vid_g,
    input  wire  [7:0] vid_b,
    input  wire        vid_hs,
    input  wire        vid_vs,
    input  wire        vid_hb,
    input  wire        vid_vb,

    // Pocket scaler (clk_vid domain)
    output reg  [23:0] video_rgb,
    output reg         video_de,
    output reg         video_hs,
    output reg         video_vs,
    output wire        video_skip,

    // scaler slot (video.json scaler_modes index, 0-7) sent in the end-of-line
    // word; any clock domain, quasi-static
    input  wire  [2:0] scaler_slot
);

assign video_skip = 1'b0;

//----------------------------------------------------------------------------
// clk_sys side: lock a mod-12 phase counter to clk_vid, copy the pixel at a
// fixed distance from the clk_vid edges
//----------------------------------------------------------------------------
localparam [3:0] PH_EDGE = 4'd2;         // vph in the cycle the synchronised edge shows
localparam [3:0] PH_CAP  = 4'd5;         // vo_hold_* loads at the end of this cycle

reg        vtog = 1'b0;                  // clk_vid
always @(posedge clk_vid) vtog <= ~vtog;

reg  [2:0] vtog_s = 3'b000;
reg  [3:0] vph = 4'd0;
reg        cap_en = 1'b0;
wire       vedge = vtog_s[2] ^ vtog_s[1];

reg [23:0] vo_hold_rgb = 24'd0;
reg  [3:0] vo_hold_t = 4'b0011;          // {hs, vs, hb, vb}

always @(posedge clk_sys) begin
    vtog_s <= {vtog_s[1:0], vtog};

    vph <= (vph == 4'd11) ? 4'd0 : vph + 4'd1;
    if (vedge && vph != PH_EDGE && vph != PH_EDGE - 4'd1 && vph != PH_EDGE + 4'd1)
        vph <= PH_EDGE + 4'd1;

    cap_en <= (vph == PH_CAP - 4'd1);    // high in the cycle with vph = PH_CAP
    if (cap_en) begin
        vo_hold_rgb <= {vid_r, vid_g, vid_b};
        vo_hold_t   <= {vid_hs, vid_vs, vid_hb, vid_vb};
    end
end

//----------------------------------------------------------------------------
// clk_vid side
//----------------------------------------------------------------------------
reg [23:0] vo_cap_rgb = 24'd0;
reg  [3:0] vo_cap_t = 4'b0011;
reg        hs_p = 1'b0, vs_p = 1'b0;     // previous hs, vs
reg        vs_pend = 1'b0;
reg [15:0] hs_dl = 16'd0;                // HS delay line (bit 0 = this clock's rise)

wire c_hs = vo_cap_t[3];
wire c_vs = vo_cap_t[2];
wire c_hb = vo_cap_t[1];
wire c_vb = vo_cap_t[0];
reg  [2:0] slot_s1 = 3'd0, slot_s2 = 3'd0, slot = 3'd0;
wire hs_rise = c_hs & ~hs_p;
wire vs_rise = c_vs & ~vs_p;

always @(posedge clk_vid) begin
    vo_cap_rgb <= vo_hold_rgb;
    vo_cap_t   <= vo_hold_t;

    hs_p  <= c_hs;
    vs_p  <= c_vs;
    hs_dl <= {hs_dl[14:0], hs_rise};

    // VS on the first hsync rise at or after the vsync rise
    video_vs <= 1'b0;
    if (vs_rise) vs_pend <= 1'b1;
    if (hs_rise && (vs_pend || vs_rise)) begin
        video_vs <= 1'b1;
        vs_pend  <= 1'b0;
    end

    // scaler slot: quasi-static from the bridge domain, taken when two
    // successive samples agree
    slot_s1 <= scaler_slot;
    slot_s2 <= slot_s1;
    if (slot_s2 == slot_s1) slot <= slot_s2;

    video_hs  <= hs_dl[HS_DLY - 4'd1];
    video_de  <= ~(c_hb | c_vb);
    video_rgb <= ~(c_hb | c_vb) ? vo_cap_rgb :
                 video_de       ? {8'd0, slot, 13'd0} :   // end-of-line word: function 0, slot in [23:13]
                                  24'd0;
end

endmodule
`default_nettype wire
