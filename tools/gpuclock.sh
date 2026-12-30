#!/bin/zsh
# Prints the Radeon's core clock / utilisation / power every second for N seconds.
for i in $(seq 1 ${1:-12}); do
  ioreg -rc AMDRadeonX4000_AMDBaffinGraphicsAccelerator -w0 2>/dev/null | grep -o '"PerformanceStatistics" = {[^}]*}' | head -1 \
    | grep -oE '"(Core Clock\(MHz\)|Device Utilization %|Total Power\(W\)|Temperature\(C\))"=[0-9]+' | tr '\n' ' '
  echo; sleep 1
done
