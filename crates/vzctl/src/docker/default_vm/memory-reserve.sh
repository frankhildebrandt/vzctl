#!/bin/bash
# Managed by vzctl. Keeps the memory beyond $1 MiB reserved as huge pages and
# opens it when the guest runs low. Reserved pages are never touched, so they
# take no memory on the Mac.
#
# Services and containers (system.slice) get a soft limit just below the open
# memory: at the limit they wait for the next step instead of being killed.
pages=/proc/sys/vm/nr_hugepages
low_mib=1024   # open more when less than this is available
brake_mib=640  # soft limit below the open memory; more than runs outside the slice

# A kernel that clears pages when it allocates them would touch the reserve.
grep -qw init_on_alloc=0 /proc/cmdline || exit 0
total_mib=$(($(awk '/^MemTotal:/ { print $2 }' /proc/meminfo) / 1024))
[ "$total_mib" -gt "$1" ] || exit 0

brake() { systemctl set-property --runtime system.slice "MemoryHigh=$1"; }

# Doubles the open memory; the last step lifts the limit.
open_more() {
  open_mib=$((open_mib * 2 < total_mib ? open_mib * 2 : total_mib))
  echo $(((total_mib - open_mib) / 2)) >$pages
  if [ "$open_mib" -lt "$total_mib" ]; then brake "$((open_mib - brake_mib))M"; else brake infinity; fi
}

echo $(((total_mib - $1) / 2)) >$pages
open_mib=$1
brake "$((open_mib - brake_mib))M"

exec {never}<> <(:) # nothing is ever written here, so `read -t` sleeps without a fork
while [ "$open_mib" -lt "$total_mib" ]; do
  while read -r key available_kib _ && [ "$key" != MemAvailable: ]; do :; done </proc/meminfo
  if [ "$available_kib" -lt $((low_mib * 1024)) ]; then open_more; else read -r -t 0.1 -u "$never"; fi
done
