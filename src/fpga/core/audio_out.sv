//============================================================================
//  audio_out - DCS DAC words (clk_sys) to the Pocket's 48 kHz I2S (clk_74a)
//
//  Source: dcs_audio's `sample` (signed 16-bit) with its one-clock
//  `sample_strobe`, one word every 3072 clk_sys (31250 Hz: the DSP's 10 MHz
//  tick / 320, SPORT1 autobuffer word period). The resampler measures the
//  real strobe period, so other word periods work as well.
//
//  Resampling (clk_sys): linear interpolation in time. On each strobe the
//  last two words (s0 older, s1 newer) and the elapsed-time counter move on.
//  When the I2S side asks for a 48 kHz sample (a toggle, synchronised), the
//  time since the last strobe is taken as a fraction f = el / P of the last
//  strobe period P (10 bits, serial divider), and the output is
//      s0 + (s1 - s0) * f
//  i.e. the DCS stream linearly interpolated and delayed by one word: every
//  input word is used, none is repeated, and the 48 kHz instants need no
//  fixed ratio between clk_sys and the audio clock (both are derived from
//  clk_74a here, but nothing depends on it). Linear interpolation is a
//  triangle (sinc^2) filter, which also takes the 31.25 kHz images down.
//  If the strobes stop (DSP held in reset, SPORT off) the output follows
//  `sample` directly after about three word periods.
//  One 18x18 multiplier (DSP block), about 120 ALMs on this side.
//
//  I2S (clk_74a, no derived clocks: everything is a register clocked by
//  clk_74a, so the SDC has nothing to declare):
//    - MCLK 12.288 MHz (average) from the template's fractional accumulator
//      (74.25 MHz * 245760 / 742500 toggles)
//    - SCLK = MCLK / 4 = 3.072 MHz, internal (the Pocket re-creates it)
//    - LRCK = SCLK / 64 = 48 kHz exact; low = left
//    - LRCK and DATA change one clk_74a after the MCLK rising edge on which
//      SCLK falls (the template changes them right after it), so they are
//      stable around the SCLK rising edge where the receiver latches
//    - data: 16 bits MSB first, the first bit one SCLK after the LRCK edge
//      (I2S), then 16 zero bits; left = right = the mono DCS stream
//  The 48 kHz request goes to clk_sys as a toggle; the reply is a 16-bit
//  register that is stable before its toggle is seen (handshake, no
//  multi-bit synchroniser).
//
//  Copyright (C) 2026 - GPL-3.0-or-later
//============================================================================

`default_nettype none

module audio_out
(
    input  wire        clk_sys,
    input  wire        clk_74a,

    input  wire [15:0] sample,           // clk_sys, signed
    input  wire        sample_strobe,    // clk_sys, one clock per word

    output reg         audio_mclk,
    output reg         audio_lrck,
    output reg         audio_dac
);

//============================================================================
// clk_sys: resampler
//============================================================================

// elapsed time since the last strobe, in clk_sys cycles (DCS: 3072 a word)
reg  [12:0] el = 13'd0;                  // saturates at 8191 (85 us, 2.7 DCS words)
reg  [12:0] per = 13'd3072;              // last strobe period
reg  signed [15:0] s0 = 16'sd0, s1 = 16'sd0;

wire el_sat = (el == 13'h1FFF);

always @(posedge clk_sys) begin
    if (sample_strobe) begin
        s0  <= s1;
        s1  <= sample;
        per <= (el < 13'd64) ? 13'd64 : el;   // guard the divider
        el  <= 13'd0;
    end
    else if (!el_sat)
        el <= el + 13'd1;
    else begin                            // no strobes: follow the DAC word
        s0 <= sample;
        s1 <= sample;
    end
end

// request from the I2S side (toggle rq_t, clk_74a)
reg         rq_t = 1'b0;
reg   [2:0] rq_s = 3'b000;
wire        rq = rq_s[2] ^ rq_s[1];

// snapshot, divide, multiply, add
reg  [12:0] n_el, n_per;
reg  signed [15:0] n_s0;
reg  signed [16:0] n_d;                  // s1 - s0
reg  [12:0] rem;                         // < n_per
reg  [10:0] q;                           // 0..1024
reg   [3:0] dcnt = 4'd0;
reg         dbusy = 1'b0, mgo = 1'b0, mgo2 = 1'b0, mgo3 = 1'b0;
reg  signed [16:0] m_a;
reg  signed [11:0] m_b;
reg  signed [28:0] m_p;
reg  signed [15:0] res = 16'sd0;         // the 48 kHz sample (read by clk_74a)
reg         ack = 1'b0;                  // toggles when res is new

wire [13:0] rem2 = {rem, 1'b0};
wire        ge   = rem2 >= {1'b0, n_per};
wire signed [16:0] sum = {n_s0[15], n_s0} + m_p[26:10];

always @(posedge clk_sys) begin
    rq_s <= {rq_s[1:0], rq_t};
    mgo  <= 1'b0;
    mgo2 <= mgo;
    mgo3 <= mgo2;

    if (rq && !dbusy) begin
        n_el  <= el;
        n_per <= per;
        n_s0  <= s0;
        n_d   <= {s1[15], s1} - {s0[15], s0};
        rem   <= el;
        q     <= 11'd0;
        dcnt  <= 4'd0;
        dbusy <= 1'b1;
    end
    else if (dbusy) begin
        if (dcnt == 4'd0 && n_el >= n_per) begin
            q     <= 11'd1024;            // a whole period or more: s1
            dbusy <= 1'b0;
            mgo   <= 1'b1;
        end
        else begin
            // restoring division: q = floor(el * 1024 / per), 10 bits
            rem  <= ge ? 13'(rem2 - {1'b0, n_per}) : rem2[12:0];
            q    <= {q[9:0], ge};
            dcnt <= dcnt + 4'd1;
            if (dcnt == 4'd9) begin
                dbusy <= 1'b0;
                mgo   <= 1'b1;
            end
        end
    end

    // (s1 - s0) * f in one DSP: registered operands, registered product
    if (mgo) begin
        m_a <= n_d;
        m_b <= {1'b0, q};
    end
    m_p <= m_a * m_b;
    if (mgo3) begin
        res <= sum[15:0];                 // lies between s0 and s1: no overflow
        ack <= ~ack;
    end
end

//============================================================================
// clk_74a: MCLK / SCLK / LRCK / DATA
//============================================================================

reg  [21:0] accum = 22'd0;
reg   [1:0] sdiv = 2'd0;                 // MCLK rises; SCLK = sdiv[1]
reg         sfall = 1'b0;                // one clk_74a after the MCLK rise where SCLK falls
reg   [4:0] bitc = 5'd0;
reg  [15:0] sh = 16'd0;
reg  [15:0] smp = 16'd0;                 // newest 48 kHz sample
reg  [15:0] frame_smp = 16'd0;           // this frame's sample (both channels)
reg   [2:0] ack_s = 3'b000;

initial begin
    audio_mclk = 1'b0;
    audio_lrck = 1'b0;
    audio_dac  = 1'b0;
end

always @(posedge clk_74a) begin
    // MCLK: 12.288 MHz average, as the APF template
    sfall <= 1'b0;
    if (accum >= 22'd742500) begin
        accum      <= accum - 22'd742500 + 22'd245760;
        audio_mclk <= ~audio_mclk;
        if (!audio_mclk) begin            // rising edge
            sdiv <= sdiv + 2'd1;
            if (sdiv == 2'd3) sfall <= 1'b1;
        end
    end
    else
        accum <= accum + 22'd245760;

    // the 48 kHz reply
    ack_s <= {ack_s[1:0], ack};
    if (ack_s[2] ^ ack_s[1]) smp <= res;

    // one SCLK period per sfall
    if (sfall) begin
        bitc      <= bitc + 5'd1;
        audio_dac <= sh[15];
        sh        <= {sh[14:0], 1'b0};
        if (bitc == 5'd31) begin
            audio_lrck <= ~audio_lrck;
            if (audio_lrck) begin         // to left: a new frame
                sh        <= smp;
                frame_smp <= smp;
                rq_t      <= ~rq_t;       // ask for the next one
            end
            else
                sh <= frame_smp;          // right: the same sample
        end
    end
end

endmodule
`default_nettype wire
