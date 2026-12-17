// tb_pocket.cpp - Verilator main and DPI helpers for sim_pocket.sv
//
// The testbench is event driven (verilator --timing): every clock, the PLL
// stand-in, the host (bridge) model and the PSRAM pin delays are SystemVerilog
// processes. This file only advances time and provides file output:
//   frames:  frame_NNNNN.rgb (32-bit xRGB little endian per pixel, the format
//            of the board simulation's frames) and frame_NNNNN.ppm
//   audio:   a 48 kHz 16-bit stereo WAV from the I2S pins
//   files:   raw byte files (a data slot read back over the bridge)
//
// Copyright (C) 2026 - GPL-3.0-or-later

#include "Vsim_pocket.h"
#include "verilated.h"
#include "svdpi.h"
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>
#include <set>
#include <ctime>

// ---------------------------------------------------------------- frames
static std::vector<uint32_t> frame_px;
static std::vector<uint32_t> line_px;
static std::string out_dir = ".";
static std::set<int> dump_set;
static int dump_every = 0;
static size_t line_w = 0;
static int lines = 0;

extern "C" void dpi_cap_setup(const char *dir, const char *list, int every)
{
	out_dir = dir;
	dump_every = every;
	std::string s = list;
	size_t p = 0;
	while (p < s.size()) {
		size_t q = s.find(',', p);
		if (q == std::string::npos) q = s.size();
		if (q > p) dump_set.insert(atoi(s.substr(p, q - p).c_str()));
		p = q + 1;
	}
}

extern "C" void dpi_cap_pixel(int rgb) { line_px.push_back(0xFF000000u | (uint32_t)(rgb & 0xFFFFFF)); }

extern "C" void dpi_cap_line()
{
	if (line_px.empty()) return;
	// the picture's width: the last full-length line (a line split by the frame
	// boundary comes out as two short pieces)
	if (line_px.size() > line_w) line_w = line_px.size();
	frame_px.insert(frame_px.end(), line_px.begin(), line_px.end());
	line_px.clear();
	lines++;
}

// returns the number of pixels in the frame that just ended; writes it out if asked for
extern "C" int dpi_cap_frame(int frame_no)
{
	dpi_cap_line();
	int n = (int)frame_px.size();
	bool want = dump_set.count(frame_no) || (dump_every > 0 && frame_no > 0 && frame_no % dump_every == 0);
	if (want && n > 0) {
		char name[1024];
		snprintf(name, sizeof name, "%s/frame_%05d.rgb", out_dir.c_str(), frame_no);
		FILE *f = fopen(name, "wb");
		if (f) { fwrite(frame_px.data(), 4, frame_px.size(), f); fclose(f); }
		snprintf(name, sizeof name, "%s/frame_%05d.ppm", out_dir.c_str(), frame_no);
		f = fopen(name, "wb");
		int w = line_w ? (int)line_w : n, h = line_w ? n / (int)line_w : 1;
		if (f) {
			fprintf(f, "P6\n%d %d\n255\n", w, h);
			for (int i = 0; i < w * h; i++) {
				uint32_t p = frame_px[i];
				uint8_t c[3] = {(uint8_t)(p >> 16), (uint8_t)(p >> 8), (uint8_t)p};
				fwrite(c, 1, 3, f);
			}
			fclose(f);
		}
	}
	frame_px.clear();
	lines = 0;
	return n;
}

extern "C" int dpi_cap_width() { return (int)line_w; }

// ---------------------------------------------------------------- WAV
static FILE *wav = nullptr;
static uint32_t wav_frames = 0;
extern "C" void dpi_wav_open(const char *path)
{
	wav = fopen(path, "wb");
	if (!wav) { perror(path); return; }
	static const char zero[44] = {0};
	fwrite(zero, 1, 44, wav);
}
extern "C" void dpi_wav_sample(int l, int r)
{
	if (!wav) return;
	int16_t s[2] = {(int16_t)l, (int16_t)r};
	fwrite(s, 2, 2, wav);
	wav_frames++;
}
extern "C" void dpi_wav_close()
{
	if (!wav) return;
	uint32_t data = wav_frames * 4;
	auto u32 = [&](uint32_t v) { fputc(v, wav); fputc(v >> 8, wav); fputc(v >> 16, wav); fputc(v >> 24, wav); };
	auto u16 = [&](uint16_t v) { fputc(v, wav); fputc(v >> 8, wav); };
	fseek(wav, 0, SEEK_SET);
	fputs("RIFF", wav); u32(36 + data); fputs("WAVEfmt ", wav);
	u32(16); u16(1); u16(2); u32(48000); u32(48000 * 4); u16(4); u16(16);
	fputs("data", wav); u32(data);
	fclose(wav);
	wav = nullptr;
}

// ---------------------------------------------------------------- raw byte files
static FILE *raw = nullptr;
extern "C" void dpi_raw_open(const char *path) { raw = fopen(path, "wb"); if (!raw) perror(path); }
extern "C" void dpi_raw_byte(int b) { if (raw) fputc(b & 0xFF, raw); }
extern "C" void dpi_raw_close() { if (raw) fclose(raw); raw = nullptr; }

extern "C" double dpi_wall() { return (double)clock() / CLOCKS_PER_SEC; }

// ---------------------------------------------------------------- main
int main(int argc, char **argv)
{
	setvbuf(stdout, nullptr, _IOLBF, 0);
	VerilatedContext *ctx = new VerilatedContext;
	ctx->commandArgs(argc, argv);
	Vsim_pocket *top = new Vsim_pocket{ctx};
	while (!ctx->gotFinish()) {
		top->eval();
		if (!top->eventsPending()) { fprintf(stderr, "no more events at %llu ps\n", (unsigned long long)ctx->time()); break; }
		ctx->time(top->nextTimeSlot());
	}
	top->final();
	delete top;
	delete ctx;
	return 0;
}
