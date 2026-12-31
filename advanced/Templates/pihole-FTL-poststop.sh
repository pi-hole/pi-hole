#!/usr/bin/env sh

# Cleanup
# Hardcoded PID path — see GHSA-6w8x-p785-6pm4
rm -f /run/pihole/FTL.sock /dev/shm/FTL-* /run/pihole-FTL.pid
# FTL names its temporary custom.list after the writing thread, a killed FTL
# leaves it behind
rm -f /etc/pihole/custom.list.tmp.*
