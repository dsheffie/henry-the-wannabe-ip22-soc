#!/bin/bash
# setup_cl.sh <aws-fpga checkout>
#
# (Re)creates hdk/cl/examples/cl_henry in an aws-fpga checkout: AWS's own
# CL_TEMPLATE (build scripts, constraints, testbench hooks -- Amazon Software
# License, so they stay in the aws-fpga tree and are not copied into henry)
# plus henry's sources:
#   f2/design/*        the F2 top level and clock-crossing logic
#   ip_hdl/*.v         the Ultra96 AXI wrapper (built with HENRY_F2 defined)
#   mipscore.v         henry_soc + r9999, sv2v-converted exactly as gen_mipscore.sh does
#   f2/verif/tests/*   XSIM tests for the AWS testbench
#   f2/constraints/*   timing constraints for the clock crossings
# R9999=<dir> uses another r9999 tree than the submodule (e.g. from a worktree).
set -eu
F2="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$F2")"
AWS="$(cd "${1:?usage: setup_cl.sh <aws-fpga checkout>}" && pwd)"
EX="$AWS/hdk/cl/examples"
CL="$EX/cl_henry"
R9999="${R9999:-$ROOT/r9999}"
[ -f "$R9999/core.sv" ] || { echo "setup_cl: no r9999 sources in $R9999 (set R9999=)" >&2; exit 1; }

[ -f "$EX/create_new_cl.py" ] || { echo "setup_cl: $EX/create_new_cl.py not found" >&2; exit 1; }
if [ -d "$CL" ]; then
  rm -rf "${CL:?}"
fi
( cd "$EX" && python3 create_new_cl.py --new_cl_name cl_henry )

# our top level replaces the template's
rm -f "$CL/design/cl_henry.sv" "$CL/design/cl_henry_defines.vh" "$CL/verif/tests/cl_henry_base_test.sv"
cp "$F2"/design/* "$CL/design/"
cp "$ROOT"/ip_hdl/axi_is_the_worst_v1_0.v "$ROOT"/ip_hdl/axi_is_the_worst_v1_0_S00_AXI.v "$CL/design/"
cp "$F2"/verif/tests/* "$CL/verif/tests/"
# clock-crossing constraints (the template's user timing file is empty)
cp "$F2"/constraints/cl_timing_user.xdc "$CL/build/constraints/cl_timing_user.xdc"

# henry_soc + r9999 -> one Verilog file, the same conversion gen_mipscore.sh runs
BUILD="$(mktemp -d)"
cp "$ROOT"/rtl/*.sv "$R9999"/*.sv "$R9999"/*.vh "$R9999"/convert_sv_to_v.py "$BUILD"/
cp "$ROOT"/rtl/*.vh "$BUILD"/ 2>/dev/null || true
( cd "$BUILD" && SV2V_DEFINES="${SV2V_DEFINES-ENABLE_DEBUG_WATCHPOINT}" python3 convert_sv_to_v.py > sv2v.log 2>&1 )
[ -s "$BUILD/mipscore.v" ] || { echo "setup_cl: sv2v produced no mipscore.v (see $BUILD/sv2v.log)" >&2; exit 1; }
cp "$BUILD/mipscore.v" "$CL/design/"
rm -rf "${BUILD:?}"

# HENRY_F2 selects the F2 memory master inside the wrapper: define it for
# simulation and synthesis
for f in "$CL"/verif/scripts/top.*.f; do
  sed -i 's/^-define CL_NAME=cl_henry$/-define CL_NAME=cl_henry\n-define HENRY_F2/' "$f"
done
sed -i 's/-verilog_define XSDB_SLV_DIS/-verilog_define XSDB_SLV_DIS -verilog_define HENRY_F2/' \
  "$CL/build/scripts/synth_cl_henry.tcl"
grep -q HENRY_F2 "$CL/verif/scripts/top.xsim.f" || { echo "setup_cl: failed to add HENRY_F2 to top.xsim.f" >&2; exit 1; }
grep -q HENRY_F2 "$CL/build/scripts/synth_cl_henry.tcl" || { echo "setup_cl: failed to add HENRY_F2 to the synth script" >&2; exit 1; }

echo "setup_cl: $CL ready (henry @ $(git -C "$ROOT" rev-parse --short HEAD), r9999 @ $(git -C "$R9999" rev-parse --short HEAD 2>/dev/null || echo '?'))"
