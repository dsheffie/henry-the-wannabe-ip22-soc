#!/usr/bin/env bash
# gen_mipscore.sh -- regenerate hdl/mipscore.v (the single Verilog file the
# ultra96v2-henry "axi_is_the_worst" IP synthesizes) from the henry SoC RTL
# (rtl/*.sv: henry_soc/mc/hpc3/ioc) + the r9999 core (r9999/*.sv), via sv2v.
#
# Run after editing any rtl/ or r9999/ .sv, then synth with
# ~/fpga/ultra96v2-henry/rebuild_henry.tcl (Vivado batch).
#
# Why a build dir: convert_sv_to_v.py globs *.sv in its CWD and sv2v must also
# see the headers (machine.vh/uop.vh/rob.vh), so we copy SoC + core sources AND
# headers into one dir. hdl/ is a symlink into the IP's hdl dir.
set -eu
ROOT="$(cd "$(dirname "$0")" && pwd)"

# --- keep the r9999 submodule current ---------------------------------------
# This script builds mipscore.v from the r9999 SUBMODULE working tree. A stale
# submodule pointer once silently shipped an OLD core to the FPGA (an l2.sv
# missing the UNCACHE_WB_TURNAROUND AXI fix -> Linux boot hang) while the sim
# used a newer tree -- a textbook sim/synth divergence that took a day to find.
# So: fast-forward the submodule to origin/<branch> before building, where <branch>
# is .gitmodules submodule.r9999.branch (default main; a henry feature branch can pin
# an r9999 feature branch, e.g. device-snoop -> inclusive-l2-v2-rebase). Only a TRUE
# fast-forward is taken: a pinned commit that is not an ancestor of origin/<branch>
# is used as-is, never replaced. If it has local modifications, warn and use as-is
# (never clobber WIP). Override with HENRY_NO_SUBMODULE_UPDATE=1. The submodule SHA
# is always echoed into the build.
SUB="$ROOT/r9999"
SUB_BRANCH="$(git -C "$ROOT" config -f .gitmodules submodule.r9999.branch 2>/dev/null || echo main)"
if [ -e "$SUB/.git" ]; then
  if [ "${HENRY_NO_SUBMODULE_UPDATE:-0}" = "1" ]; then
    echo "[gen_mipscore] submodule update SKIPPED (HENRY_NO_SUBMODULE_UPDATE=1)"
  elif ! git -C "$SUB" diff --quiet 2>/dev/null || ! git -C "$SUB" diff --cached --quiet 2>/dev/null; then
    echo "[gen_mipscore] WARNING: r9999 submodule has LOCAL changes -- using as-is, NOT updating" >&2
  else
    git -C "$SUB" fetch -q origin 2>/dev/null || echo "[gen_mipscore] WARNING: submodule fetch failed (offline?) -- using current checkout" >&2
    if [ -n "$(git -C "$SUB" rev-list -n1 HEAD..origin/$SUB_BRANCH 2>/dev/null)" ]; then
      if git -C "$SUB" merge-base --is-ancestor HEAD "origin/$SUB_BRANCH" 2>/dev/null; then
        echo "[gen_mipscore] r9999 submodule was BEHIND origin/$SUB_BRANCH -- fast-forwarding"
        git -C "$SUB" checkout -q "origin/$SUB_BRANCH"
      else
        echo "[gen_mipscore] WARNING: r9999 submodule is NOT an ancestor of origin/$SUB_BRANCH -- using the pinned commit as-is" >&2
      fi
    fi
  fi
  echo "[gen_mipscore] r9999 submodule @ $(git -C "$SUB" rev-parse --short HEAD 2>/dev/null) -- $(git -C "$SUB" log -1 --format=%s 2>/dev/null | cut -c1-60)"
fi

BUILD="${BUILD:-/tmp/henry_mipscore_build${IP28:+_ip28}}"   # per config: both can build at once
rm -rf "$BUILD"; mkdir -p "$BUILD"

cp "$ROOT"/rtl/*.sv   "$BUILD"/ 2>/dev/null || true
cp "$ROOT"/rtl/*.vh   "$BUILD"/ 2>/dev/null || true
cp "$ROOT"/r9999/*.sv "$BUILD"/ 2>/dev/null || true
cp "$ROOT"/r9999/*.vh "$BUILD"/ 2>/dev/null || true
cp "$ROOT"/r9999/convert_sv_to_v.py "$BUILD"/

echo "[gen_mipscore] $(ls "$BUILD"/*.sv | wc -l) .sv + $(ls "$BUILD"/*.vh 2>/dev/null | wc -l) .vh -> sv2v"

# henry-specific sv2v -D defines, injected at build time so the r9999 submodule's
# machine.vh can stay == origin/main.  The default is a production build: no debug
# infra.  HENRY_DEBUG turns it all on (machine.vh: HW_TOPDOWN + the watchpoint; the
# S00 wrapper: perf counters and debug readbacks); ENABLE_GPR_SHADOW adds the 32x32
# GPR copy read at 0x0E.  Both make a 100 MHz Ultra96 build hard to route.
#   ./gen_mipscore.sh                                  # production
#   SV2V_DEFINES="HENRY_DEBUG" ./gen_mipscore.sh       # debug / perf-counter build
#   SV2V_DEFINES="HENRY_DEBUG ENABLE_GPR_SHADOW" ./gen_mipscore.sh
# IP28=1: the Indigo2 board (docs/ip28-bringup.md) around the R10000 core (44-bit VAs,
# 64-entry JTLB, MIPS IV), no Newport, at 50 MHz (clk50.xdc: the 8254, RTC and RPSS
# dividers follow CORE_MHZ).  The Indigo2 is R10000-only.
if [ -n "${IP28:-}" ]; then
  : "${SV2V_DEFINES=ENABLE_R10000 ENABLE_IP28 DISABLE_NEWPORT CORE_MHZ=50}"
fi
: "${SV2V_DEFINES=}"
export SV2V_DEFINES
echo "[gen_mipscore] sv2v extra defines: ${SV2V_DEFINES:-<none>}"
( cd "$BUILD" && python3 convert_sv_to_v.py )

[ -s "$BUILD/mipscore.v" ] || { echo "[gen_mipscore] ERROR: empty mipscore.v (sv2v failed?)" >&2; exit 1; }
cp "$BUILD/mipscore.v" "$ROOT"/hdl/mipscore.v
echo "[gen_mipscore] wrote hdl/mipscore.v ($(wc -c < "$ROOT"/hdl/mipscore.v) bytes)"

# Copy the canonical AXI IP wrapper files (versioned here in ip_hdl/) into the
# IP's hdl dir alongside mipscore.v. Keeping our versions in-repo means the IP
# repo's hdl/ is pure build output (mipscore.v is gitignored there) and the axi
# wrapper edits (e.g. the SCC Rx path) live under version control we actually use.
cp "$ROOT"/ip_hdl/*.v "$ROOT"/hdl/
# the wrappers are plain Verilog (not sv2v'd): carry the wrapper-side defines in
for d in HENRY_DEBUG ENABLE_GPR_SHADOW; do
  case " $SV2V_DEFINES " in
    *" $d "*)
      for f in "$ROOT"/hdl/axi_is_the_worst_v1_0*.v; do
        sed -i "1i \`define $d 1" "$f"
      done
      echo "[gen_mipscore] wrappers: \`define $d"
      ;;
  esac
done
echo "[gen_mipscore] copied $(ls "$ROOT"/ip_hdl/*.v | wc -l) AXI IP wrapper file(s) ip_hdl/ -> hdl/"
echo "[gen_mipscore] modules: $(grep -oE 'module (henry_soc|ioc|mc|hpc3|core_l1d_l1i)' "$ROOT"/hdl/mipscore.v | sort -u | tr '\n' ' ')"
