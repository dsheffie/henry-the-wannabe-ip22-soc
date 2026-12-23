#!/bin/bash
# check_build.sh <build dir> -- is this F2 build usable on the FPGA?  Exit 0 only if so.
# <build dir> = $CL_DIR/build (checkpoints/, reports/, scripts/*.vivado.log), or a copy.
# A build that finished but would not work is a FAILED build: no AFI is made from it.
#   - routing did not meet timing (the kit still packages a post_route.VIOLATED.dcp)
#   - post-route WNS/TNS/WHS/THS < 0, or "constraints are met" missing
#   - check_timing: unclocked registers or unconstrained internal endpoints
#   - any CRITICAL WARNING not in f2/check_build.allow (one regex per line, with a reason)
set -u
B=${1:?usage: check_build.sh <build dir>}
HERE=$(cd "$(dirname "$0")" && pwd)
ALLOW="$HERE/check_build.allow"
fail=0
bad() {
  echo "FAIL: $*"
  fail=1
}

ls "$B"/checkpoints/*.post_route.VIOLATED.dcp > /dev/null 2>&1 && bad "post-route checkpoint is VIOLATED"
T=$(ls -t "$B"/reports/*.post_route_timing.rpt 2>/dev/null | head -1)
if [ -z "$T" ]; then
  bad "no post_route_timing.rpt"
elif grep -q "WNS(ns)" "$T"; then
  # a full report_timing_summary: the data row two lines below the WNS(ns) header
  read -r wns tns _ _ whs ths _ _ wpws tpws _ < <(awk '/WNS\(ns\)/ {getline; getline; print; exit}' "$T")
  echo "post-route: WNS $wns TNS $tns WHS $whs THS $ths WPWS $wpws"
  for v in "$wns" "$tns" "$whs" "$ths" "$wpws" "$tpws"; do
    awk -v x="$v" 'BEGIN {exit !(x == "" || x + 0 < 0)}' && bad "negative or missing slack ($v) in $(basename "$T")"
  done
  grep -q "All user specified timing constraints are met" "$T" || bad "timing constraints not met ($(basename "$T"))"
  grep -E "^There (are|is) [1-9][0-9]* (register/latch pins with no clock|register/latch pins which need to be checked|pins that are not constrained for maximum delay)" "$T" \
    | grep -q . && bad "check_timing found unclocked or unconstrained endpoints"
else
  # the AWS F2 kit writes report_timing (worst setup paths per group), not a summary
  n=$(grep -c "^Slack (MET)" "$T")
  worst=$(grep -m1 -E "^Slack \((MET|VIOLATED)\)" "$T" | awk '{print $4}')
  echo "post-route: $n setup paths listed, worst slack $worst"
  [ "$n" -gt 0 ] || bad "no slack lines in $(basename "$T")"
  grep -q "^Slack (VIOLATED)" "$T" && bad "violated paths in $(basename "$T")"
fi

L=$(ls -t "$B"/scripts/*.vivado.log 2>/dev/null | head -1)
if [ -z "$L" ]; then
  bad "no vivado log"
else
  cw=$(grep "^CRITICAL WARNING" "$L" | sort -u)
  if [ -f "$ALLOW" ]; then
    cw=$(echo "$cw" | grep -v -E -f <(grep -v -E '^\s*(#|$)' "$ALLOW" | sed 's/\s*#.*$//'))
  fi
  if [ -n "$cw" ]; then
    echo "$cw" | head -40
    bad "$(echo "$cw" | wc -l) critical warning(s) not on the allowlist"
  fi
  grep -q "^ERROR" "$L" && bad "Vivado ERROR lines in $(basename "$L")"
  # the AWS kit's own post-route check: no path with negative setup OR hold slack
  if grep -q "Checking the negative slack path" "$L"; then
    grep -q "SUCCESS: Design has no negative slack path" "$L" || bad "the kit found negative setup or hold slack"
  fi
fi

if [ $fail = 0 ]; then
  echo "BUILD OK"
else
  echo "BUILD NOT USABLE"
fi
exit $fail
