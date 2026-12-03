/*
 * iss_shim.cc -- what r9999's golden-ISS device models (sgi_hpc/mc/scsi) link against
 * but henry_tb does not carry.  r9999's own sgi_shim.cc cannot be used here: it also
 * stubs sgi_newport, which henry_tb takes from the board driver (the real model).
 *  - g_cmodel: indysim's L1 cache model hook, off (stays null, so dram_rd/wr are
 *    never reached)
 *  - chd_reader: the MAME CHD disk reader (needs libchdr); henry_tb boots raw images
 *  - globals::ip28: the Indigo2 R10000 board knob, defined in r9999's top.cc (ooo_core)
 */
#include <cstdlib>
#include "cache_model.hh"
#include "chd_reader.hh"
#include "globals.hh"
#include "interpret.hh"

cache_model *g_cmodel = nullptr;
bool globals::ip28 = false;

chd_reader::~chd_reader() {}
bool chd_reader::open(int) {
  return false;
}
bool chd_reader::is_magic(const uint8_t *) {
  return false;
}
void chd_reader::read_block(uint64_t, uint8_t *) {
  abort();
}
uint8_t cache_model::dram_rd(uint32_t) {
  abort();
}
void cache_model::dram_wr(uint32_t, uint8_t) {
  abort();
}

/* ooo_core mirrors the ISS device models' DMA into its separate checker ISS (top.cc);
 * henry_tb's devices are the RTL, so there is nothing to mirror */
void sgi_dma_wrote(state_t *, uint64_t, size_t) {
}
