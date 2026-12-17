//============================================================================
//  Wolf Unit - CMOS (NVRAM) save slot on the bridge (0x40000000-0x4000BFFF)
//
//  The board's CMOS is 24,576 16-bit words (midway_wunit nv_* port, port B of
//  the CMOS block RAM, clocked by clk_sys, one clock read latency). The save
//  file is 49,152 bytes (0xC000, the MiSTer MRAs' nvram size for every Wolf
//  Unit game), 16-bit words little-endian: file bytes 2n, 2n+1 = CMOS word n
//  low, high byte (the MiSTer .nvm layout, so saves move between the cores).
//  The bridge is big-endian: file bytes 0..3 of a word are [31:24]..[7:0].
//
//  APF loads the file with bridge writes before Reset Exit, and at Quit /
//  power-off (after Reset Enter) reads the same range back with bridge
//  reads. Both go, in order, through one small dual-clock FIFO (gray-coded
//  pointers) into clk_sys, so back-to-back accesses cannot be lost or
//  reordered. Reads are buffered by one word (KB-004/KB-008): the address is
//  latched at the bridge_rd strobe, the two CMOS words are read in clk_sys
//  and returned with a toggle; the host takes the word on its NEXT
//  transaction (tens of clk_74a cycles later; the round trip here is ~12).
//
//  Size table (KB-001/002/255): after dataslot_allcomplete (never while APF
//  is still delivering slots) the block searches the Dataslot ID/Size table
//  (datatable port A) for the entry whose id is SLOT_ID and writes SIZE into
//  its size word, so that the exit flush also creates a missing file. If no
//  entry has that id it uses position FALLBACK_POS. Done once per power-up.
//
//  rd_data / rd_hit: see core_top's bridge_rd_data mux.
//============================================================================

`default_nettype none

module cmos_save #(
    parameter [15:0] SLOT_ID      = 16'd2,
    parameter [31:0] SIZE         = 32'h0000C000,   // bytes
    parameter  [4:0] FALLBACK_POS = 5'd2
)(
    // bridge (clk_74a)
    input  wire        clk_74a,
    input  wire [31:0] bridge_addr,
    input  wire        bridge_rd,
    input  wire        bridge_wr,
    input  wire [31:0] bridge_wr_data,
    output reg  [31:0] rd_data,
    output reg         rd_hit,

    input  wire        dataslot_allcomplete,
    output reg   [9:0] datatable_addr,
    output reg         datatable_wren,
    output reg  [31:0] datatable_data,
    input  wire [31:0] datatable_q,

    // board CMOS port (clk_sys)
    input  wire        clk_sys,
    output reg  [14:0] nv_addr,
    output reg         nv_we,
    output reg  [15:0] nv_din,
    input  wire [15:0] nv_dout,
    output wire        busy             // clk_sys: a bridge access is in flight
);

localparam [13:0] NWORDS = SIZE[15:2];  // 32-bit words in the file (12288)

// ============================================================ clk_74a: FIFO write side
wire sel = (bridge_addr[31:16] == 16'h4000);

// entry: {is_read, word index[13:0], data[31:0]}
localparam EW = 47;
reg  [EW-1:0] mem [0:3];
reg     [2:0] wbin = 3'd0, wgray = 3'd0;
reg     [2:0] rgray_s1 = 3'd0, rgray_s2 = 3'd0;     // read pointer into clk_74a
reg     [2:0] rgray = 3'd0;                          // clk_sys
wire    [2:0] wbin_n  = wbin + 3'd1;
wire          full    = (wgray == {~rgray_s2[2:1], rgray_s2[0]});
wire          push    = (bridge_wr || bridge_rd) && sel;

always @(posedge clk_74a) begin
    rgray_s1 <= rgray;
    rgray_s2 <= rgray_s1;
    if (push && !full) begin
        mem[wbin[1:0]] <= {bridge_rd, bridge_addr[15:2], bridge_wr_data};
        wbin  <= wbin_n;
        wgray <= wbin_n ^ (wbin_n >> 1);
    end
end

// read response back into clk_74a
reg  [31:0] resp_word = 32'd0;          // clk_sys, stable after resp_tog flips
reg         resp_tog  = 1'b0;
reg   [2:0] resp_s    = 3'd0;
always @(posedge clk_74a) begin
    resp_s <= {resp_s[1:0], resp_tog};
    if (bridge_rd) begin
        rd_hit <= sel;
        if (sel) rd_data <= 32'd0;      // until the word arrives
    end
    if (resp_s[2] != resp_s[1])
        rd_data <= resp_word;
end
initial begin rd_hit = 1'b0; rd_data = 32'd0; end

// ============================================================ clk_sys: FIFO read side
reg   [2:0] wgray_s1 = 3'd0, wgray_s2 = 3'd0;
reg   [2:0] rbin = 3'd0;
wire  [2:0] rbin_n = rbin + 3'd1;
wire        empty  = (rgray == wgray_s2);

localparam [2:0] S_IDLE = 3'd0, S_W1 = 3'd1, S_R0 = 3'd2, S_R1 = 3'd3, S_R2 = 3'd4, S_R3 = 3'd5;
reg   [2:0] st = S_IDLE;
reg         e_in;                       // word index inside the CMOS
reg  [13:0] e_w;
reg  [31:0] e_d;
reg  [15:0] lo;

initial begin nv_addr = 15'd0; nv_we = 1'b0; nv_din = 16'd0; end

always @(posedge clk_sys) begin
    wgray_s1 <= wgray;
    wgray_s2 <= wgray_s1;
    nv_we    <= 1'b0;

    case (st)
        S_IDLE: if (!empty) begin
            // entry was written >= 2 clk_74a cycles before its pointer arrived
            {e_d} <= mem[rbin[1:0]][31:0];
            e_w   <= mem[rbin[1:0]][45:32];
            e_in  <= (mem[rbin[1:0]][45:32] < NWORDS);
            rbin  <= rbin_n;
            rgray <= rbin_n ^ (rbin_n >> 1);
            if (mem[rbin[1:0]][46]) begin
                st <= S_R0;
            end
            else begin
                // first CMOS word: file bytes 0 (low), 1 (high)
                nv_addr <= {mem[rbin[1:0]][45:32], 1'b0};
                nv_din  <= {mem[rbin[1:0]][23:16], mem[rbin[1:0]][31:24]};
                nv_we   <= (mem[rbin[1:0]][45:32] < NWORDS);
                st      <= S_W1;
            end
        end
        S_W1: begin
            nv_addr <= {e_w, 1'b1};
            nv_din  <= {e_d[7:0], e_d[15:8]};
            nv_we   <= e_in;
            st      <= S_IDLE;
        end
        S_R0: begin nv_addr <= {e_w, 1'b0}; st <= S_R1; end
        S_R1: begin nv_addr <= {e_w, 1'b1}; st <= S_R2; end   // RAM takes word 0's address
        S_R2: begin lo <= nv_dout;          st <= S_R3; end   // word 0 out; RAM takes word 1's
        S_R3: begin
            resp_word <= e_in ? {lo[7:0], lo[15:8], nv_dout[7:0], nv_dout[15:8]} : 32'd0;
            resp_tog  <= ~resp_tog;
            st        <= S_IDLE;
        end
        default: st <= S_IDLE;
    endcase
end

assign busy = (st != S_IDLE) || !empty;

// ============================================================ size table entry (clk_74a)
localparam [2:0] D_WAIT = 3'd0, D_ADDR = 3'd1, D_LAT = 3'd2, D_CMP = 3'd3, D_WR = 3'd4, D_DONE = 3'd5;
reg  [2:0] dst = D_WAIT;
reg  [4:0] pos = 5'd0;
reg  [1:0] lat = 2'd0;
reg        allc_d = 1'b0;

initial begin datatable_addr = 10'd0; datatable_wren = 1'b0; datatable_data = 32'd0; end

always @(posedge clk_74a) begin
    allc_d         <= dataslot_allcomplete;
    datatable_wren <= 1'b0;
    case (dst)
        D_WAIT: if (dataslot_allcomplete && !allc_d) begin pos <= 5'd0; dst <= D_ADDR; end
        D_ADDR: begin datatable_addr <= {4'd0, pos, 1'b0}; lat <= 2'd0; dst <= D_LAT; end
        D_LAT:  begin lat <= lat + 2'd1; if (lat == 2'd2) dst <= D_CMP; end   // address + output registers
        D_CMP:  if (datatable_q == {16'd0, SLOT_ID}) dst <= D_WR;
                else if (pos == 5'd31) begin pos <= FALLBACK_POS; dst <= D_WR; end
                else begin pos <= pos + 5'd1; dst <= D_ADDR; end
        D_WR:   begin
                    datatable_addr <= {4'd0, pos, 1'b1};
                    datatable_data <= SIZE;
                    datatable_wren <= 1'b1;
                    dst <= D_DONE;
                end
        default: ;                      // D_DONE: once per power-up
    endcase
end

endmodule
`default_nettype wire
