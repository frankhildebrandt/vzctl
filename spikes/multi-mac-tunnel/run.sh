#!/bin/zsh
# usage: run.sh [aes|cha|none] [chunk] [tso 0|1] [mtu] [seconds]
# Two vmnet networks on one Mac stand in for two Macs. Stops only its own
# processes; the owner always gets SIGTERM so that vmnet releases the CIDRs.
set -u
cd ${0:h}
CRYPTO=${1:-aes} CHUNK=${2:-1440} TSO=${3:-0} MTU=${4:-1400} SECS=${5:-2}
N1=10.231.80 N2=10.231.81 RUN=$PWD/.run BIN=$PWD/.build/release/meshspike
swift build -c release || exit 1
codesign -f -s - --entitlements meshspike.entitlements $BIN || exit 1
rm -rf $RUN; mkdir $RUN
T1= T2= S= O=
cleanup() {
  for p in $T1 $T2 $S; do kill -TERM $p 2>/dev/null; done; sleep 0.7
  [[ -n $S ]] && kill -KILL $S 2>/dev/null
  [[ -n $O ]] && kill -TERM $O 2>/dev/null && wait $O
  grep -h STATS $RUN/t1.log $RUN/t2.log 2>/dev/null; tail -1 $RUN/owner.log
}
trap cleanup EXIT; trap 'exit 130' INT TERM
$BIN owner $N1.1 $N2.1 $RUN $MTU > $RUN/owner.log 2>&1 & O=$!
for i in {1..50}; do grep -q 'OWNER_READY\|FAIL' $RUN/owner.log && break; sleep 0.1; done
grep -q OWNER_READY $RUN/owner.log || { cat $RUN/owner.log; exit 1 }
$BIN tap $RUN/net0.blob 47001 47002 $N1.1 $N1.50 $CRYPTO $CHUNK $TSO > $RUN/t1.log 2>&1 & T1=$!
$BIN tap $RUN/net1.blob 47002 47001 $N2.1 $N2.50 $CRYPTO $CHUNK $TSO > $RUN/t2.log 2>&1 & T2=$!
$BIN serve $N2.1 47100 > $RUN/s.log 2>&1 & S=$!
sleep 1
ping -q -i 0.1 -c 20 $N1.50 | tail -2
$BIN send $N1.50 47100 $SECS 1
$BIN send $N1.50 47100 $SECS 4
