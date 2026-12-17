#
# UMK3 / Wolf Unit fit test - core constraints
#   general[0] = clk_sys 96 MHz, general[1] = clk_vid 8 MHz, general[2] = clk_vid_90
#   clk_sys and clk_vid share a VCO and are related; they stay in one group
#   (video_out.sv locks its handoff to clk_vid's real phase).
#
set_clock_groups -asynchronous \
 -group { bridge_spiclk } \
 -group { clk_74a } \
 -group { clk_74b } \
 -group { ic|mp1|mf_pllbase_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk \
          ic|mp1|mf_pllbase_inst|altera_pll_i|general[1].gpll~PLL_OUTPUT_COUNTER|divclk \
          ic|mp1|mf_pllbase_inst|altera_pll_i|general[2].gpll~PLL_OUTPUT_COUNTER|divclk }

# from the MiSTer build: the 34010 core is written for a two-cycle internal path
set_multicycle_path -setup -end 2 -from [get_registers {*|tms34010:cpu|*}] -to [get_registers {*|tms34010:cpu|*}]
set_multicycle_path -hold  -end 1 -from [get_registers {*|tms34010:cpu|*}] -to [get_registers {*|tms34010:cpu|*}]

# ==== VIDEO + AUDIO OUTPUT (agent 3) ====
# video_out.sv: the board's pixel is copied into vo_hold_* (clk_sys) at a
# clk_sys phase locked to clk_vid, 5-7 clk_sys cycles after a clk_vid rising
# edge, and sampled by clk_vid into vo_cap_*. Launch is therefore always at
# least 5 clk_sys periods before the capturing clk_vid edge (setup 5, -start)
# and never in the clk_sys period after it (hold 4, -start: hold relationship
# 0 ns, conservative). The old clock-wide multicycle (setup 2 -end) is gone: it
# allowed 135 ns for data the board can launch 10.4 ns before a clk_vid edge.
# Every other clk_sys -> clk_vid path (the vtog synchroniser back is
# clk_vid -> clk_sys) keeps the default single-period analysis.
set_multicycle_path -setup -start 5 -from [get_registers {*|video_out:*|vo_hold_*}] -to [get_registers {*|video_out:*|vo_cap_*}]
set_multicycle_path -hold  -start 4 -from [get_registers {*|video_out:*|vo_hold_*}] -to [get_registers {*|video_out:*|vo_cap_*}]
# audio_out.sv: MCLK/LRCK/DAC are plain registers on clk_74a (no derived
# clocks). clk_sys <-> clk_74a crossings are toggle handshakes (rq_t -> rq_s,
# ack -> ack_s; res is stable before its toggle is seen), already cut by the
# asynchronous clock groups above. video_out's scaler_slot synchroniser
# (slot_s1) comes from the clk_74a config registers, also cut.
# ==== end VIDEO + AUDIO OUTPUT (agent 3) ====

# bridge config registers are static while the board runs
set_false_path -from [get_registers {*cfg[*]*}]

# ==== ROM DOWNLOAD / CONFIG REGS (agent 1) ====
# rom_cfg's clk_sys copies of the per-game registers only change while the
# board is held in reset (rom_cfg.sv), so nothing that reads them is a real
# 96 MHz path (gfx_slots feeds the blitter's address mapping, prog_base the
# program cache's line address).
set_false_path -from [get_registers {*|rom_cfg:rcfg|q_*}]

# ---- frame store PSRAMs (cram0 + cram1, fs_psram.sv): synchronous burst at clk_sys.
# cram*_clk is clk_sys inverted through a DDIO, so the PSRAM samples our outputs
# half a clk_sys period after they leave, and its read data (launched on its CLK)
# is caught by the fast input registers one full clk_sys period after that
# (multicycle 2; fs_psram RCAP = LC + 3 assumes this).
# Datasheet (AS1C8M16PL, 108 MHz column): tSP 3 ns, tHD 2 ns, tACLK 7 ns, tKOH 2 ns.
create_generated_clock -name cram0_clk -invert \
 -source [get_pins {ic|mp1|mf_pllbase_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}] [get_ports {cram0_clk}]
create_generated_clock -name cram1_clk -invert \
 -source [get_pins {ic|mp1|mf_pllbase_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}] [get_ports {cram1_clk}]
foreach c {0 1} {
    set ps_out [get_ports "cram${c}_a[*] cram${c}_dq[*] cram${c}_adv_n cram${c}_ce0_n cram${c}_oe_n cram${c}_we_n cram${c}_cre cram${c}_ub_n cram${c}_lb_n"]
    set_output_delay -clock cram${c}_clk -max  3.5 $ps_out
    set_output_delay -clock cram${c}_clk -min -2.0 $ps_out
    set_input_delay  -clock cram${c}_clk -max  7.5 [get_ports "cram${c}_dq[*]"]
    set_input_delay  -clock cram${c}_clk -min  2.0 [get_ports "cram${c}_dq[*]"]
    set_multicycle_path -setup -end 2 -from [get_clocks cram${c}_clk] -to [get_clocks {ic|mp1|mf_pllbase_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}]
    set_multicycle_path -hold  -end 1 -from [get_clocks cram${c}_clk] -to [get_clocks {ic|mp1|mf_pllbase_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}]
}

# ==== SDRAM (agent 5) ====
# Pocket SDRAM AS4C32M16MSA-6BIN (1.8 V mobile SDR, CL3) driven by wolf/sdram.sv.
# dram_clk is clk_sys inverted through a DDIO output (sdramclk_ddr), so the chip
# takes commands, address and write data half a clk_sys period after the FPGA
# launches them. Chip input setup/hold (tCMS/tCAS/tCDS 2.0 ns, tCMH/tCAH/tCDH
# 1.0 ns) plus 0.3 ns of clock/signal trace skew either way.
create_generated_clock -name dram_clk -invert \
 -source [get_pins {ic|mp1|mf_pllbase_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}] [get_ports {dram_clk}]
set dram_out [get_ports {dram_a[*] dram_ba[*] dram_dqm[*] dram_dq[*] dram_ras_n dram_cas_n dram_we_n}]
set_output_delay -clock dram_clk -max  2.3 $dram_out
set_output_delay -clock dram_clk -min -1.3 $dram_out
# Read data: valid tAC(CL3) 5.5 ns after a dram_clk edge, held tOH 2.5 ns after
# the next one; up to 0.6 ns of clock-out plus data-back trace on the max side,
# none on the min side (hold is the tight side of this scheme).
set_input_delay -clock dram_clk -max 6.1 [get_ports {dram_dq[*]}]
set_input_delay -clock dram_clk -min 2.5 [get_ports {dram_dq[*]}]
# sdram.sv registers DQ (dq_reg) on the clk_sys edge one and a half clocks after
# the dram_clk edge that launches the word (READ at clk n, word 0 taken at n+4 =
# CAS latency 3 + half a clock): setup is checked against 1.5 periods and hold
# against 0.5 periods (no hold multicycle: a new word comes every clock).
set_multicycle_path -setup -end 2 -from [get_clocks {dram_clk}] -to [get_clocks {ic|mp1|mf_pllbase_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}]
