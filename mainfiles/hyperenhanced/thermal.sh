#!/system/bin/sh
# Stops the Xiaomi thermal daemons while one of your games is in the foreground
# and starts them again afterwards. `stop` keeps an init service down until it is
# started again, so the restore step (and the exit trap) matter.
#
# v1.7.1: `stop` leaves the limits mi_thermald already wrote in place (traced on the POCO X6 Pro:
# it writes "cpuN <kHz>" to thermal_message/cpu_limits, and the Mali ceiling is cooling_device state).
# After stopping, release_limits() writes the hardware maximum back, so a game no longer runs
# on a cap frozen at whatever the temperature was when it started.

MODDIR=${XU_MODDIR:-${0%/*}}
. "$MODDIR/lib.sh"
load_conf

L() { log thermal "$@"; }

# paths can be overridden for testing
CPUFREQ_DIR=${XU_CPUFREQ:-/sys/devices/system/cpu/cpufreq}
TM_CPU_LIMITS=${XU_TM_CPU_LIMITS:-/sys/class/thermal/thermal_message/cpu_limits}
THERMAL_SYS=${XU_THERMAL_SYS:-/sys/class/thermal}

# release_limits: shell builtins only (no process is started).
release_limits() {
  [ "$THERMAL_RELEASE" = 1 ] || return 0
  _rl=""
  if [ -w "$TM_CPU_LIMITS" ]; then
    for _p in "$CPUFREQ_DIR"/policy*; do
      [ -r "$_p/cpuinfo_max_freq" ] || continue
      read -r _m < "$_p/cpuinfo_max_freq" || continue
      case $_m in ''|*[!0-9]*) continue ;; esac
      _n=${_p##*policy}
      if echo "cpu$_n $_m" > "$TM_CPU_LIMITS" 2>/dev/null; then
        _rl="$_rl cpu$_n=$_m"
      fi
    done
  fi
  if [ "$THERMAL_RELEASE_GPU" = 1 ]; then
    for _c in "$THERMAL_SYS"/cooling_device*; do
      [ -r "$_c/type" ] || continue
      read -r _t < "$_c/type" || continue
      case $_t in
        devfreq-*mali*)
          if echo 0 > "$_c/cur_state" 2>/dev/null; then
            _rl="$_rl gpu_cdev=0"
          fi ;;
      esac
    done
  fi
  L "released limits:${_rl:- (nothing written)}"
}

gaming=0
miss=0
nlog=0
chk=0
rel=0

restore() {
  for d in $THERMAL_DAEMONS; do
    start "$d" >/dev/null 2>&1
  done
  [ "$gaming" = 1 ] && L "game no longer visible -> started: $THERMAL_DAEMONS"
  gaming=0
  miss=0
  rel=0
}

poll_once() {
  hit=0
  game_hit && hit=1

  if [ "$hit" = 1 ]; then
    miss=0
    if [ "$gaming" = 0 ]; then
      gaming=1
      chk=0
      L "game active: $fg${gadj:+ (adj=$gadj)} [$THERMAL_DETECT mode]"
    fi
    # getprop is a process (and $( ) another one): ask on the first poll of a game session and then
    # every 5th poll, not on every poll (v1.6.1: 4 processes per daemon pair every poll)
    if [ "$chk" -le 0 ]; then
      stopped_now=0
      for d in $THERMAL_DAEMONS; do
        if [ "$(getprop init.svc.$d)" = running ]; then
          stop "$d" >/dev/null 2>&1
          stopped_now=1
          nlog=$((nlog + 1))
          [ "$nlog" -le 30 ] && L "stopped $d"
        fi
      done
      # once per game session, and again whenever a daemon had to be stopped again
      if [ "$stopped_now" = 1 ] || [ "$rel" = 0 ]; then
        [ "$stopped_now" = 1 ] && sleep 1
        release_limits
        rel=1
      fi
      chk=5
    fi
    chk=$((chk - 1))
  elif [ "$gaming" = 1 ]; then
    miss=$((miss + 1))
    [ "$miss" -ge "$THERMAL_RESTORE_MISS" ] && restore
  fi
}

main() {
  [ "$THERMAL_CTL" = 1 ] || exit 0
  single_instance thermal
  trap 'restore; exit 0' TERM INT HUP
  wait_boot
  sleep 40
  L "=== boot: thermal watcher started (detect=$THERMAL_DETECT, daemons: $THERMAL_DAEMONS) ==="
  while :; do
    poll_once
    sleep "$THERMAL_POLL"
  done
}

[ -n "$XU_SOURCE_ONLY" ] && return 0
main
