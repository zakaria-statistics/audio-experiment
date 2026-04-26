#!/bin/bash
LOG=/tmp/rvc-monitor.log
echo "=== Monitor started: $(date) ===" > $LOG
PREV_UNDERRUN=0
PREV_LOG_SIZE=0
while true; do
  TS=$(date "+%H:%M:%S")
  GPU=$(nvidia-smi --query-gpu=memory.used,memory.total,utilization.gpu,temperature.gpu,power.draw --format=csv,noheader,nounits 2>/dev/null | tr -d " ")
  MEM=$(free -m | awk 'NR==2 {printf "%d/%d", $3, $2}')
  SWAP=$(free -m | awk 'NR==3 {print $3}')
  CPU_LOAD=$(awk '{print $1, $2, $3}' /proc/loadavg)
  APPLIO=$(pgrep -c -f "python.*app.py")
  SI=$(pactl list sink-inputs short 2>/dev/null | wc -l)
  SO=$(pactl list source-outputs short 2>/dev/null | wc -l)
  UR=$(grep -c "underrun occurred" /tmp/applio.log 2>/dev/null || echo 0)
  UR_DELTA=$(( UR - PREV_UNDERRUN ))
  PREV_UNDERRUN=$UR
  LS=$(stat -c%s /tmp/applio.log 2>/dev/null || echo 0)
  LS_DELTA=$(( LS - PREV_LOG_SIZE ))
  PREV_LOG_SIZE=$LS
  echo "$TS | gpu=$GPU | mem=$MEM swap=${SWAP}M | load=$CPU_LOAD | applio=$APPLIO | sink_in=$SI src_out=$SO | xruns=$UR(+$UR_DELTA) | log+${LS_DELTA}B" >> $LOG
  sleep 5
done
