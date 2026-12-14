#!/system/bin/sh
# Touch tuning while a game is open: touchfeature HAL modes 0-7, Game Turbo touch switch 10002 and the
# Goodix touch IC rate. Everything is written ONCE and nothing is ever read.
#
#  - NOTHING is written at boot. The phone keeps its normal power-saving touch values.
#  - game becomes visible: the game values are written once (TOUCH_MODES, switch 10002 = 1, IC 480Hz).
#    Then nothing more happens to the touch settings while the game runs.
#  - game gone: the baseline is written once (TOUCH_DEFAULTS, switch 10002 reset like Game Turbo does it,
#    IC back to 240Hz). The baseline is built in, nothing is read to find it.
#  - the only loop is the game detection (same as thermal.sh), it does not touch the HAL or the IC.
#  - a marker file (same boot only) lets a watcher that was killed during a game write the baseline
#    when it starts again.
#
# !! DO NOT touch /sys/class/touch/touch_dev/touch_doze_analysis
#    Writing 0 there makes the IC run at ~230Hz until reboot, despite returning EXIT:0.
# !! DO NOT unbind goodix_ts.0 at runtime
#    goodix_core is a dependency of mediatek_drm; unbinding crashes the device.
MODDIR=${XU_MODDIR:-${0%/*}}
. "$MODDIR/lib.sh"
load_conf

L() { log touch "$@"; }
MARK=$DATA/touch.active
BOOTID=${XU_BOOTID:-/proc/sys/kernel/random/boot_id}

T_ID=""        # HAL ids that are written: modes first, then the Game Turbo switch
IC_USE=0       # 1 = the report-rate node is handled
active=0
miss=0

# add_target <id> <game value> <baseline value> <name> [1 = Game Turbo switch]
add_target() {
  case " $T_ID " in
    *" $1 "*) L "id $1 ($4) is already in the list, skipped"; return ;;
  esac
  T_ID="$T_ID $1"
  eval "TV_$1=$2; DF_$1=$3; NM_$1=$4; FK_$1=${5:-0}"
}

build_targets() {
  T_ID=""
  if [ "$TOUCH_ENABLE" = 1 ]; then
    for _p in $TOUCH_MODES; do
      _m=${_p%%:*}
      _v=${_p##*:}
      case $_m in ''|*[!0-9]*) continue ;; esac
      case $_v in ''|*[!0-9]*) continue ;; esac
      _d=""
      for _q in $TOUCH_DEFAULTS; do
        [ "${_q%%:*}" = "$_m" ] && _d=${_q##*:}
      done
      case $_d in *[!0-9]*) _d="" ;; esac
      [ -n "$_d" ] || L "mode $_m has no baseline in TOUCH_DEFAULTS, it will not be restored"
      add_target "$_m" "$_v" "$_d" "mode$_m"
    done
  fi
  if [ "$TOUCHFEAT_ENABLE" = 1 ] && [ -n "$TOUCHFEAT_ID" ]; then
    add_target "$TOUCHFEAT_ID" "$TOUCHFEAT_VALUE" "$TOUCHFEAT_DEFAULT" "switch$TOUCHFEAT_ID" 1
  fi
  IC_USE=0
  if [ "$TOUCH480_ENABLE" = 1 ]; then
    if [ -e "$TOUCH480_NODE" ]; then
      IC_USE=1
    else
      L "WARN: $TOUCH480_NODE not found - touch IC rate skipped"
    fi
  fi
}

# the node is an on/off switch: 0 gives 240HZ, anything else gives 480HZ
ic_write() {
  case $1 in
    240) _w=0 ;;
    *) _w=$1 ;;
  esac
  echo "$_w" > "$TOUCH480_NODE" 2>/dev/null
}

write_game() {
  for _i in $T_ID; do
    eval "_v=\$TV_$_i"
    hal_set "$_i" "$_v"
  done
  [ "$IC_USE" = 1 ] && ic_write "$TOUCH480_RATE"
  return 0
}

# baseline: modes get their TOUCH_DEFAULTS value, the Game Turbo switch gets the reset Game Turbo itself
# sends (or TOUCHFEAT_DEFAULT if no reset code is set), the IC its default rate
write_baseline() {
  for _i in $T_ID; do
    eval "_d=\$DF_$_i; _fk=\$FK_$_i"
    if [ "$_fk" = 1 ]; then
      if [ -n "$TOUCHFEAT_RESET_CODE" ]; then
        hal_reset "$_i"
      else
        hal_set "$_i" "$TOUCHFEAT_DEFAULT"
      fi
    elif [ -n "$_d" ]; then
      hal_set "$_i" "$_d"
    fi
  done
  [ "$IC_USE" = 1 ] && ic_write "$TOUCH480_DEFAULT"
  return 0
}

note() { # note game|baseline
  _s=""
  for _i in $T_ID; do
    eval "_nm=\$NM_$_i; _fk=\$FK_$_i"
    if [ "$1" = game ]; then
      eval "_x=\$TV_$_i"
    elif [ "$_fk" = 1 ] && [ -n "$TOUCHFEAT_RESET_CODE" ]; then
      _x=reset
    else
      eval "_x=\$DF_$_i"
    fi
    [ -n "$_x" ] && _s="$_s $_nm=$_x"
  done
  if [ "$IC_USE" = 1 ]; then
    [ "$1" = game ] && _s="$_s ic=${TOUCH480_RATE}Hz" || _s="$_s ic=${TOUCH480_DEFAULT}Hz"
  fi
  echo "$_s"
}

boot_id() {
  _b=""
  read -r _b < "$BOOTID" 2>/dev/null
  echo "$_b"
}

# marker = "a game session was running in this boot"
set_marker() { boot_id > "$MARK" 2>/dev/null; }

marker_this_boot() {
  [ -f "$MARK" ] || return 1
  _m=""
  read -r _m < "$MARK" 2>/dev/null
  _cur=$(boot_id)
  if [ -n "$_m" ] && [ "$_m" = "$_cur" ]; then
    return 0
  fi
  rm -f "$MARK"
  return 1
}

cleanup() {
  if [ "$active" = 1 ]; then
    [ "$TOUCH_RESTORE" = 1 ] && write_baseline
    rm -f "$MARK"
    L "watcher stopped during a game -> baseline written:$(note baseline)"
  fi
  exit 0
}

main() {
  if [ "$TOUCH_ENABLE" != 1 ] && [ "$TOUCH480_ENABLE" != 1 ] && [ "$TOUCHFEAT_ENABLE" != 1 ]; then
    L "disabled in config.conf"
    exit 0
  fi
  single_instance touch
  trap cleanup TERM INT HUP

  wait_boot
  sleep "$TOUCH_BOOT_DELAY"
  build_targets
  L "=== watcher started, nothing is written at boot and nothing is read (detect=$THERMAL_DETECT, poll ${TOUCH_POLL}s) ==="
  L "game values:$(note game) | baseline:$(note baseline)"
  if [ -z "$T_ID" ] && [ "$IC_USE" != 1 ]; then
    L "nothing to do"
    exit 0
  fi

  # marker of THIS boot = the watcher died during a game. Game still visible: the loop below simply
  # starts a new session. Game gone: the baseline is written now.
  if marker_this_boot; then
    if game_hit; then
      L "marker of this boot found, game still visible -> new session"
    else
      [ "$TOUCH_RESTORE" = 1 ] && write_baseline
      L "marker of this boot found, game gone -> baseline written:$(note baseline)"
    fi
    rm -f "$MARK"
  fi

  while :; do
    if game_hit; then
      miss=0
      if [ "$active" = 0 ]; then
        active=1
        set_marker
        write_game
        L "game visible: $fg${gadj:+ (adj=$gadj)} -> game values written once:$(note game)"
      fi
    elif [ "$active" = 1 ]; then
      miss=$((miss + 1))
      if [ "$miss" -ge "$TOUCH_MISS" ]; then
        active=0
        miss=0
        if [ "$TOUCH_RESTORE" = 1 ]; then
          write_baseline
          L "game not visible -> baseline written once:$(note baseline)"
        else
          L "game not visible (TOUCH_RESTORE=0, values left as they are)"
        fi
        rm -f "$MARK"
      fi
    fi
    sleep "$TOUCH_POLL"
  done
}

[ -n "$XU_SOURCE_ONLY" ] && return 0
main
