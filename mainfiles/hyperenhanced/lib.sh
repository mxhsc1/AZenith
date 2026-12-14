#!/system/bin/sh
# Shared helpers (sourced by memory.sh / codec.sh / action.sh)

DATA=${XU_DATA:-/data/adb/hyperenhanced}
CONF=$DATA/config.conf

mkdir -p "$DATA" 2>/dev/null
chmod 700 "$DATA" 2>/dev/null

# log <name> <message...>   -> $DATA/<name>.log, rotated at 256 KB
# The size is checked on the first call of a process and then every 20th call, not on every line
# (the check is a fork + exec of wc).
_LOGN=0
log() {
  _lf="$DATA/$1.log"; shift
  _LOGN=$((_LOGN + 1))
  if [ $((_LOGN % 20)) -eq 1 ] && [ -f "$_lf" ]; then
    _sz=$(( $(wc -c < "$_lf" 2>/dev/null) + 0 ))
    [ "$_sz" -gt 262144 ] && mv -f "$_lf" "$_lf.old"
  fi
  echo "$(date '+%m-%d %H:%M:%S') $*" >> "$_lf"
}

# single_instance <name>: a second copy of the same watcher (service.sh run twice, a manual start)
# exits at once. The pid file lives in /dev (tmpfs, gone at reboot) and a stale pid is ignored.
single_instance() {
  _pf=${XU_RUN:-/dev}/.hyperenhanced_$1.pid
  _op=""
  [ -f "$_pf" ] && read -r _op < "$_pf" 2>/dev/null
  case $_op in ''|*[!0-9]*) _op="" ;; esac
  if [ -n "$_op" ] && [ "$_op" != "$$" ] && [ -r "/proc/$_op/cmdline" ]; then
    if tr '\0' ' ' < "/proc/$_op/cmdline" 2>/dev/null | grep -q "$1\.sh"; then
      exit 0
    fi
  fi
  echo $$ > "$_pf" 2>/dev/null
}

wait_boot() {
  while [ "$(getprop sys.boot_completed)" != "1" ]; do sleep 3; done
}

# num <value> <default>  -> value if it is an unsigned integer, else default
num() {
  case $1 in
    ''|*[!0-9]*) echo "$2" ;;
    *) echo "$1" ;;
  esac
}

# ---- Xiaomi touchfeature HAL (shared by touch.sh, action.sh, touchcheck.sh) ----
HAL=vendor.xiaomi.hw.touchfeature.ITouchFeature/default

# hal_get <id>  -> HV = current value (decimal); returns 1 if it can not be read.
# Reply is "Parcel( [0xOFF:] <status> <value> ... 'ascii')": the first 8-hex word is the status
# (must be 0), the second one the value. Shell builtins only, apart from the service call itself.
hal_get() {
  HV=""
  _ho=$(service call "$HAL" "${TOUCH_GET_CODE:-1}" i32 "${TOUCH_DISPLAY:-0}" i32 "$1" 2>/dev/null) || return 1
  _ho=${_ho#*Parcel\(}
  _hq="'"
  _ho=${_ho%%"$_hq"*}
  _hn=0
  for _hw in $_ho; do
    case $_hw in 0x*|*[!0-9a-fA-F]*) continue ;; esac
    [ "${#_hw}" = 8 ] || continue
    if [ "$_hn" = 0 ]; then
      [ "$_hw" = 00000000 ] || return 1
      _hn=1
    else
      HV=$((0x$_hw))
      [ "$HV" -gt 2147483647 ] && HV=$((HV - 4294967296))
      # -1 (ffffffff) = the HAL has no value for this id; treat it as unreadable, never as a value
      [ "$HV" -ge 0 ] && return 0
      HV=""
      return 1
    fi
  done
  return 1
}

# hal_set <id> <value>
hal_set() {
  service call "$HAL" "${TOUCH_SET_CODE:-9}" i32 "${TOUCH_DISPLAY:-0}" i32 "$1" i32 "$2" >/dev/null 2>&1
}

# hal_reset <id>: the call Game Turbo makes when a switch goes off (HAL log: "modeReset id:0, mode:N").
# Needs TOUCHFEAT_RESET_CODE (binder transaction code, 7 on the POCO X6 Pro); afterwards the id reads -1 = unset.
hal_reset() {
  [ -n "$TOUCHFEAT_RESET_CODE" ] || return 1
  service call "$HAL" "$TOUCHFEAT_RESET_CODE" i32 "${TOUCH_DISPLAY:-0}" i32 "$1" >/dev/null 2>&1
}

thermal_conf_block() {
  cat <<'CFG'

# ---- thermal daemon control (stop them only while a game is in front) ----
THERMAL_CTL=1
# init services stopped while gaming and started again afterwards.
# NEVER add android.hardware.thermal-service.mediatek here.
THERMAL_DAEMONS="mi_thermald thermald"
# package names; more can go in /data/adb/hyperenhanced/games.txt (one per line, applies live)
GAMES=""
THERMAL_POLL=2
# polls without the game visible before the daemons are started again
THERMAL_RESTORE_MISS=3
# adj   = the game counts while its process is visible (survives floating windows,
#         popups, split screen). Reads /proc/<pid>/oom_score_adj, very cheap.
# focus = the game counts only while it has window focus (dumpsys, any popup breaks it)
THERMAL_DETECT=adj
# adj mode: process adj at or below this counts as visible (0 = focused, 100 = visible)
THERMAL_ADJ_MAX=100
# focus mode only: 1 = query the foreground app only while a game process exists
THERMAL_PRECHECK=1
# Stopping mi_thermald does NOT lift the limits it already set: they stay frozen at the value they had when
# the game started (cpu_limits per cluster, and the Mali cooling state = GPU ceiling).
# 1 = write the hardware maximum into thermal_message/cpu_limits when the daemons are stopped
THERMAL_RELEASE=1
# 1 = also set the Mali cooling device state to 0 (lifts the GPU ceiling, e.g. 601 MHz -> 1400 MHz). More heat.
THERMAL_RELEASE_GPU=1
CFG
}

touch_conf_block() {
  cat <<'CFG'

# ---- touch tuning while a game is open ----
# NOTHING is written at boot, and nothing is ever READ: when a game from games.txt becomes visible the
# game values are written ONCE and then left alone; when the game is gone the baseline below is written
# ONCE. The only thing that keeps running is the game detection (same as the thermal control:
# THERMAL_DETECT, games.txt, GAMES).
TOUCH_ENABLE=1
# seconds to wait after boot before the game detection starts (no writes happen here)
TOUCH_BOOT_DELAY=15
# seconds between game checks (game detection only)
TOUCH_POLL=1
# consecutive checks without the game visible before it counts as minimized/closed
TOUCH_MISS=1
# touchfeature HAL modes written while a game is visible (mode:value). Mode 8 is left alone on purpose.
TOUCH_MODES="0:1 1:1 2:4 3:2 4:2 5:2 6:1 7:2"
# baseline written when the game is gone (the power-saving values read from the phone with no game)
TOUCH_DEFAULTS="0:0 1:0 2:3 3:2 4:2 5:2 6:1 7:2"
# 1 = write the baseline when the game is gone, 0 = leave the values as they are
TOUCH_RESTORE=1
# binder transaction codes of the touchfeature HAL: 1 = get (display, mode), 9 = set (display, mode, value)
# (only the diagnostics read; touch.sh does not)
TOUCH_GET_CODE=1
TOUCH_SET_CODE=9
TOUCH_DISPLAY=0

# ---- Game Turbo touch switch 10002 ----
# Written as setModeValue(0, 10002, 1) (code 9) while a game is visible and reset when it is gone with the
# call Game Turbo itself sends when a switch goes off (code 7 with display 0 and the id; the id then reads -1
# = unset). It can not be read back, so the baseline for it is the reset. Found by tracing Game Turbo on a
# POCO X6 Pro; "modeReset id:0, mode:10002" shows up in logcat when the reset arrives.
# 10001 and 10003 are not touched. TOUCHFEAT_RESET_CODE empty = write TOUCHFEAT_DEFAULT instead of resetting.
TOUCHFEAT_ENABLE=1
TOUCHFEAT_ID=10002
TOUCHFEAT_VALUE=1
TOUCHFEAT_RESET_CODE=7
TOUCHFEAT_DEFAULT=0
CFG
}

touch480_conf_block() {
  cat <<'CFG'

# ---- touch IC report rate (Goodix GT9916R, goodix_ts.0), handled by touch.sh with the settings above ----
# Game value written once when a game starts, baseline written once when it is gone. Nothing at boot.
# The node is an on/off switch, not a rate: writing 0 gives 240HZ and ANY other value gives 480HZ
# (60, 120, 240 were all accepted and still gave 480HZ). So the module writes 0 for 240 and the number
# itself otherwise. Use 240 or 480 for the two keys below.
TOUCH480_ENABLE=1
TOUCH480_NODE=/sys/devices/platform/goodix_ts.0/switch_report_rate
TOUCH480_RATE=480
TOUCH480_DEFAULT=240
CFG
}

vm_conf_block() {
  cat <<'CFG'

# ---- VM values by app (memory.sh) ----
# SWAPPINESS / VFS_CACHE_PRESSURE / WATERMARK_SCALE_FACTOR above are the NORMAL values: written once
# after boot and used for every app that is not a game. While a package from the [game] section of
# games.txt is active (same detection as net.sh / thermal.sh / touch.sh) the GAME_ values below are
# written instead, and the normal values are written back once the game is gone.
# 0 for a watermark value = the ROM's own value (read before the first write).
GAME_SWAPPINESS=60
GAME_VFS_CACHE_PRESSURE=100
GAME_WATERMARK_SCALE_FACTOR=120
GAME_MIN_FREE_KB=32768
# seconds between game checks (reads /proc only, writes only when the profile changes)
VM_POLL=2
# the same profile must be seen this many checks in a row before it is written
VM_CONFIRM=2
CFG
}

boost_conf_block() {
  cat <<'CFG'

# ---- boost config file (thermalbreakboostconfig.xml) ----
# 0 = injected by your metamodule (NoMount / Hybrid Mount) from the module system/vendor/etc/. If it is not
#     active ~20 s after boot, bootcfg.sh bind-mounts it itself as a fallback
# 1 = always bind-mount it from post-fs-data (old behaviour)
BOOST_BIND=0
CFG
}

net_conf_block() {
  cat <<'CFG'

# ---- network preset by app (PingPimp presets, applied by net.sh itself) ----
# PingPimp is an app now with nothing a script can call, so net.sh writes the same 25 sysctl values of each
# preset and nothing else (no TCP congestion control, no Wi-Fi low-latency mode). Sections of games.txt:
# [game] > [streaming] > [social media] > [browsing] > [outdoor] > [download]; an app in none of them gets NET_DEFAULT.
# Turn Smart Auto off in the PingPimp app (net.sh does nothing while it is on, they would fight).
NET_ENABLE=1
NET_DEFAULT=download
# order the sections are checked in (after [game])
NET_ORDER="streaming social browsing outdoor download"
# seconds between checks (reads /proc only)
NET_POLL=2
# the same target must be seen this many checks in a row before the preset is switched
NET_CONFIRM=2
# a non-game app counts only while its process adj is at or below this (0 = focused)
NET_ADJ_MAX=0
# 1 = also require the real foreground package to be that app (one dumpsys call, only when an app has adj <= NET_ADJ_MAX)
NET_CONFIRM_FG=1
# seconds to wait after boot (the PingPimp app applies its saved preset at boot; net.sh also re-applies
# when it notices its values were changed)
NET_BOOT_DELAY=90
# unused since PingPimp became an app (kept so old configs stay valid)
NET_WRITE_PRESET=0
PINGPIMP_DIR=/data/adb/modules/PingPimp
CFG
}

GAMES_FILE=$DATA/games.txt

# games.txt is split into sections:   [game]  [streaming]  [social media]  [browsing] ...
# Lines before the first header count as [game] (old files keep working). Only [game] feeds the
# thermal and touch control; the other sections only pick the network preset (net.sh).
# ("social media" and "social" are the same section)
#
# CACHE: the file is parsed ONCE into SECT_<section> variables and parsed again only when it changed.
# The change check is `-nt` against a stamp file, a shell builtin, so a normal poll starts no process.
# v1.6.1 parsed the file on every call through tr / sed / echo pipelines (~20 processes per call, ~130
# per net.sh poll); the watchers together created >100 processes per second, which is what filled the
# kernel's cred_jar slab.
_GS_STAMP=$DATA/.stamp.${0##*/}
_GS_LOADED=0
_GS_VARS=""

games_load() {
  for _gv in $_GS_VARS; do unset "$_gv"; done
  _GS_VARS=""
  [ -f "$GAMES_FILE" ] || return 0
  _cr=$(printf '\r')
  _sec=game
  while IFS= read -r _l || [ -n "$_l" ]; do
    while :; do
      case $_l in *"$_cr") _l=${_l%"$_cr"} ;; *) break ;; esac
    done
    case $_l in ''|'#'*) continue ;; esac
    _t=${_l%%#*}
    case $_t in
      *'['*']'*)
        _n=${_t#*[}; _n=${_n%%]*}
        _n=$(echo "$_n" | tr 'A-Z' 'a-z' | tr -s ' \t' ' ' | sed 's/^ //; s/ $//')
        case $_n in 'social media'|social) _n=social ;; esac
        _sec=$_n
        continue ;;
    esac
    set -f; set -- $_t; set +f
    [ -n "$1" ] || continue
    case $_sec in ''|*[!a-z0-9_]*) continue ;; esac
    _gv=SECT_$_sec
    case " $_GS_VARS " in *" $_gv "*) ;; *) _GS_VARS="$_GS_VARS $_gv" ;; esac
    eval "$_gv=\"\${$_gv} \$1\""
  done < "$GAMES_FILE"
}

# re-parse when this process has not parsed yet, or games.txt is not older than the stamp
games_sync() {
  if [ "$_GS_LOADED" != 1 ] || [ ! "$_GS_STAMP" -nt "$GAMES_FILE" ]; then
    : > "$_GS_STAMP" 2>/dev/null
    games_load
    _GS_LOADED=1
  fi
}

# sect_get <section>  -> SECT_R = the packages of the section, space separated (no process started)
sect_get() {
  games_sync
  _sw=$1
  case $_sw in 'social media') _sw=social ;; esac
  SECT_R=""
  case $_sw in ''|*[!a-z0-9_]*) return 0 ;; esac
  eval "SECT_R=\$SECT_$_sw"
}

# sect_pkgs <section>  -> one package per line
sect_pkgs() {
  sect_get "$1"
  for _sp in $SECT_R; do echo "$_sp"; done
}

# default games.txt (created if missing); an old file without section headers gets the
# non-game sections appended once (its existing lines stay in [game])
ensure_games_file() {
  if [ ! -f "$GAMES_FILE" ]; then
    cat > "$GAMES_FILE" <<'TXT'
# Packages, one per line. Changes apply within a few seconds.
# Find a package name: open the app, then run the "Action" button of this module
# (or: su -c 'dumpsys activity activities | grep -m1 topResumedActivity')
#
# [game]    thermal daemons stopped + touch modes written + PingPimp "game" preset
# [streaming] / [social media] / [browsing] / [outdoor] / [download]
#           only pick the PingPimp preset (net.sh). Any app not listed anywhere gets NET_DEFAULT
#           from config.conf (download).

[game]
com.roblox.client
# add your Levi Launcher package here (the Action button prints the foreground package)

[streaming]
com.discord
com.netflix.mediaclient
com.amazon.avod.thirdpartyclient

[social media]
com.instagram.android
com.whatsapp
TXT
    return 0
  fi
  grep -q '^[[:space:]]*\[' "$GAMES_FILE" 2>/dev/null && return 0
  cat >> "$GAMES_FILE" <<'TXT'

# ---- sections added by HyperEnhanced ----
# everything above this line is [game]. Do not add games below the next header.
[streaming]
com.discord
com.netflix.mediaclient
com.amazon.avod.thirdpartyclient

[social media]
com.instagram.android
com.whatsapp
TXT
}

# GAMELIST = GAMES from config.conf + the [game] packages of games.txt (cached, see games_sync)
build_gamelist() {
  games_sync
  GAMELIST="$GAMES $SECT_game"
}

# package name of the app in the foreground -> FGP (dumpsys is the expensive part: call it rarely)
fg_get() {
  FGP=""
  _fl=$(dumpsys activity activities 2>/dev/null | grep -m1 -E 'topResumedActivity|mResumedActivity')
  case $_fl in *' '*/*) ;; *) return 0 ;; esac
  _fl=${_fl%%/*}
  FGP=${_fl##* }
  case $FGP in *[!A-Za-z0-9_.]*) FGP="" ;; esac
}
fg_pkg() {
  fg_get
  echo "$FGP"
}

# one pidof for the whole list: is any process of any listed game alive?
any_game_alive() {
  set -f
  _aw=$(pidof $GAMELIST 2>/dev/null)
  set +f
  [ -n "$_aw" ]
}

# _vis_pkg <package>: sets fg / gadj and returns 0 when a process of it is visible (oom_score_adj read
# with the builtin `read`, no cat)
_vis_pkg() {
  for _vp in $(pidof "$1" 2>/dev/null); do
    _va=""
    read -r _va 2>/dev/null < "${XU_PROC:-/proc}/$_vp/oom_score_adj"
    case $_va in ''|*[!0-9-]*) continue ;; esac
    if [ "$_va" -le "$THERMAL_ADJ_MAX" ]; then
      fg=$1
      gadj=$_va
      return 0
    fi
  done
  return 1
}

# adj mode: is a process of any listed game visible (or focused)? sets fg / gadj
# Normal cost: one pidof per call (the package that was visible last time is tried first; when nothing
# of the list is running at all a single pidof for the whole list answers).
GAME_LAST=""
game_visible() {
  if [ -n "$GAME_LAST" ] && _vis_pkg "$GAME_LAST"; then
    return 0
  fi
  if ! any_game_alive; then
    GAME_LAST=""
    return 1
  fi
  for _gg in $GAMELIST; do
    [ "$_gg" = "$GAME_LAST" ] && continue
    if _vis_pkg "$_gg"; then
      GAME_LAST=$_gg
      return 0
    fi
  done
  GAME_LAST=""
  return 1
}

# game_hit -> 0 while one of your games is active (same rule for thermal.sh and touch.sh)
game_hit() {
  build_gamelist
  fg=""
  gadj=""
  set -f
  set -- $GAMELIST
  set +f
  [ $# -gt 0 ] || return 1
  if [ "$THERMAL_DETECT" = focus ]; then
    if [ "$THERMAL_PRECHECK" != 1 ] || any_game_alive; then
      fg_get
      fg=$FGP
      # (v1.6.1 matched an empty foreground name against the double spaces of the list)
      [ -n "$fg" ] && case " $GAMELIST " in *" $fg "*) return 0 ;; esac
    fi
    return 1
  fi
  game_visible
}

# conf_set KEY VALUE -> replace KEY=... in config.conf, or append it
conf_set() {
  if grep -q "^$1=" "$CONF" 2>/dev/null; then
    sed -i "s/^$1=.*/$1=$2/" "$CONF" 2>/dev/null
  else
    echo "$1=$2" >> "$CONF"
  fi
}

write_conf() {
  cat > "$CONF" <<'CFG'
# HyperEnhanced settings. Changes apply on the next boot.

# ---- zram ----
ZRAM_GB=6
# first algorithm in this list that your kernel supports is used
ZRAM_ALGO="lz4kd lz4"
ZRAM_STREAMS=4

# ---- VM ----
# NORMAL values (every app that is not a game). The GAME_ values are further down.
# swappiness 100: with zram, swapping app memory is cheap, dropping file cache (and re-reading it
# from storage / dm-verity) is not. Tuned from a log of an 8 GB phone that had ~4 GB swapped out.
SWAPPINESS=100
VFS_CACHE_PRESSURE=100
PAGE_CLUSTER=0
# how early kswapd starts freeing memory (kernel default 10, 0 = leave the ROM's value alone)
WATERMARK_SCALE_FACTOR=100
# free-memory floor in kB (0 = leave the ROM's value alone). Bigger = fewer direct-reclaim stalls
MIN_FREE_KB=24576
# writeback: smaller bursts, earlier background flush
DIRTY_RATIO=15
DIRTY_BG_RATIO=5
# auto  = written at boot, watched ENFORCE_WATCH seconds; if nothing changed the values the
#         loop stops (written once). If something did change them, it keeps enforcing.
# loop  = enforce every ENFORCE_INTERVAL seconds forever
# once  = write once at boot, never again
ENFORCE_MODE=auto
ENFORCE_INTERVAL=10
ENFORCE_WATCH=900

# ---- writeback / I/O ----
DIRTY_WRITEBACK_CS=1500
DIRTY_EXPIRE_CS=500
READ_AHEAD_KB=128
# empty = leave the I/O scheduler to AZenith / the ROM
IO_SCHEDULER=""

# ---- last-resort swapfile (0 = disabled and deleted) ----
# off by default: once zram is full, paging to flash causes freezes; better to let apps get killed
SWAPFILE_MB=0
# free space that must remain on /data after creating the swapfile
SWAPFILE_RESERVE_MB=4096

# ---- LHDC codec forcing ----
CODEC_ENABLE=1
# seconds between checks of the active Bluetooth device (each check is one dumpsys call)
CODEC_POLL=30
# 0 = send the request once per connection only; N = also re-send every N seconds while connected
CODEC_RECHECK=0
# 0 = never send blindly; N = if the ROM's dump shows no active device, send every N seconds
CODEC_FALLBACK=0
CFG
  thermal_conf_block >> "$CONF"
  touch_conf_block >> "$CONF"
  boost_conf_block >> "$CONF"
  net_conf_block >> "$CONF"
  vm_conf_block >> "$CONF"
  touch480_conf_block >> "$CONF"
  echo "CONF_REV=2" >> "$CONF"
  echo "CONF_REV=3" >> "$CONF"
  echo "CONF_REV=6" >> "$CONF"
}

load_conf() {
  [ -f "$CONF" ] || write_conf
  grep -q '^THERMAL_CTL=' "$CONF" 2>/dev/null || thermal_conf_block >> "$CONF"
  grep -q '^THERMAL_RELEASE=' "$CONF" 2>/dev/null || printf '\n# 1 = write the hardware maximum into thermal_message/cpu_limits when the thermal daemons are stopped (their last limits stay frozen otherwise)\nTHERMAL_RELEASE=1\n# 1 = also set the Mali cooling device state to 0 (lifts the GPU ceiling). More heat.\nTHERMAL_RELEASE_GPU=1\n' >> "$CONF"
  grep -q '^TOUCH_ENABLE=' "$CONF" 2>/dev/null || touch_conf_block >> "$CONF"
  grep -q '^TOUCH480_ENABLE=' "$CONF" 2>/dev/null || touch480_conf_block >> "$CONF"
  grep -q '^BOOST_BIND=' "$CONF" 2>/dev/null || boost_conf_block >> "$CONF"
  grep -q '^NET_ENABLE=' "$CONF" 2>/dev/null || net_conf_block >> "$CONF"
  grep -q '^NET_CONFIRM_FG=' "$CONF" 2>/dev/null || printf '# 1 = confirm a non-game app with the real foreground package (dumpsys, only when an app has adj <= NET_ADJ_MAX)\nNET_CONFIRM_FG=1\n' >> "$CONF"
  ensure_games_file
  # codec: old defaults (poll 15, re-send every 300 s, blind timer 90 s) -> once per connection
  sed -i 's/^CODEC_POLL=15$/CODEC_POLL=30/; s/^CODEC_RECHECK=300$/CODEC_RECHECK=0/; s/^CODEC_FALLBACK=90$/CODEC_FALLBACK=0/' "$CONF" 2>/dev/null
  # memory: move the old defaults to the new ones, add the new keys
  if grep -q '^SWAPPINESS=30$' "$CONF" 2>/dev/null && grep -q '^VFS_CACHE_PRESSURE=120$' "$CONF" 2>/dev/null; then
    sed -i 's/^SWAPPINESS=30$/SWAPPINESS=100/; s/^VFS_CACHE_PRESSURE=120$/VFS_CACHE_PRESSURE=100/' "$CONF" 2>/dev/null
  fi
  grep -q '^WATERMARK_SCALE_FACTOR=' "$CONF" 2>/dev/null || printf '\n# how early kswapd starts freeing memory (kernel default 10, 0 = leave the ROM value alone)\nWATERMARK_SCALE_FACTOR=100\n' >> "$CONF"
  grep -q '^ENFORCE_MODE=' "$CONF" 2>/dev/null || printf '# auto = watch ENFORCE_WATCH s, stop if nothing changed the values; loop = forever; once = write once\nENFORCE_MODE=auto\n' >> "$CONF"
  grep -q '^ENFORCE_WATCH=' "$CONF" 2>/dev/null || printf 'ENFORCE_WATCH=900\n' >> "$CONF"
  if ! grep -q '^GAME_SWAPPINESS=' "$CONF" 2>/dev/null; then
    # first run of the per-app VM profiles: the old shared defaults (100/100/100) become the new
    # normal values; anything you set yourself is left alone
    if grep -q '^SWAPPINESS=100$' "$CONF" && grep -q '^VFS_CACHE_PRESSURE=100$' "$CONF" \
       && grep -q '^WATERMARK_SCALE_FACTOR=100$' "$CONF"; then
      sed -i 's/^VFS_CACHE_PRESSURE=100$/VFS_CACHE_PRESSURE=50/; s/^WATERMARK_SCALE_FACTOR=100$/WATERMARK_SCALE_FACTOR=20/' "$CONF" 2>/dev/null
    fi
    vm_conf_block >> "$CONF"
  fi
  if grep -q '^TOUCH_ENABLE=' "$CONF" 2>/dev/null; then
    # older configs: add the keys that are still used, move the old default mode list to the new one
    grep -q '^TOUCH_POLL=' "$CONF" 2>/dev/null || printf '\n# seconds between game checks\nTOUCH_POLL=1\n' >> "$CONF"
    grep -q '^TOUCH_MISS=' "$CONF" 2>/dev/null || printf '# checks without the game visible before it counts as minimized\nTOUCH_MISS=1\n' >> "$CONF"
    grep -q '^TOUCH_RESTORE=' "$CONF" 2>/dev/null || printf '# 1 = write the defaults when no game is visible\nTOUCH_RESTORE=1\n' >> "$CONF"
    grep -q '^TOUCH_DEFAULTS=' "$CONF" 2>/dev/null || printf '# written when the game is gone\nTOUCH_DEFAULTS="0:0 1:0 2:3 3:2 4:2 5:2 6:1 7:2"\n' >> "$CONF"
    sed -i 's/^TOUCH_MODES="0:1 2:4 3:2 4:2 5:2 6:1 7:2 8:1"$/TOUCH_MODES="0:1 1:1 2:4 3:2 4:2 5:2 6:1 7:2"/; s/^TOUCH_POLL=2$/TOUCH_POLL=1/' "$CONF" 2>/dev/null
  fi
  # config revision 2: values tuned from memory logs (one time; later edits are kept)
  if ! grep -q '^CONF_REV=2$' "$CONF" 2>/dev/null; then
    conf_set ZRAM_GB 6
    conf_set SWAPPINESS 100
    conf_set VFS_CACHE_PRESSURE 100
    conf_set WATERMARK_SCALE_FACTOR 100
    conf_set MIN_FREE_KB 24576
    conf_set DIRTY_RATIO 15
    conf_set DIRTY_BG_RATIO 5
    conf_set SWAPFILE_MB 0
    conf_set GAME_SWAPPINESS 60
    conf_set GAME_VFS_CACHE_PRESSURE 100
    conf_set GAME_WATERMARK_SCALE_FACTOR 120
    conf_set GAME_MIN_FREE_KB 32768
    echo "CONF_REV=2" >> "$CONF"
  fi
  # config revision 3: PingPimp became an app, net.sh applies the presets itself
  if ! grep -q '^CONF_REV=3$' "$CONF" 2>/dev/null; then
    conf_set NET_BOOT_DELAY 90
    echo "CONF_REV=3" >> "$CONF"
  fi
  # config revision 6 (v1.6): one Game Turbo switch (10002), no touch watching, IC baseline written as 0 for 240.
  # Unused from now on: TOUCH_RECHECK, TOUCH_REAPPLY_DELAYS, TOUCH480_WAIT/_INTERVAL/_FORCE_WRITE,
  # TOUCHFEAT_FOLLOW_ID, TOUCHFEAT_RESPONSE_ID, TOUCHFEAT_SHAKING_ID.
  if ! grep -q '^CONF_REV=6$' "$CONF" 2>/dev/null; then
    grep -q '^TOUCH_GET_CODE=' "$CONF" 2>/dev/null || printf '\n# touchfeature HAL transaction codes (get/set) and display\nTOUCH_GET_CODE=1\nTOUCH_SET_CODE=9\nTOUCH_DISPLAY=0\n' >> "$CONF"
    grep -q '^TOUCHFEAT_ENABLE=' "$CONF" 2>/dev/null || printf '\nTOUCHFEAT_ENABLE=1\n' >> "$CONF"
    grep -q '^TOUCHFEAT_ID=' "$CONF" 2>/dev/null || printf '# Game Turbo touch switch written while a game is open and reset afterwards (10001/10003 are not used)\nTOUCHFEAT_ID=10002\n' >> "$CONF"
    grep -q '^TOUCHFEAT_VALUE=' "$CONF" 2>/dev/null || printf 'TOUCHFEAT_VALUE=1\n' >> "$CONF"
    grep -q '^TOUCHFEAT_RESET_CODE=' "$CONF" 2>/dev/null || printf '# transaction code of the reset call Game Turbo sends when a switch goes off (empty = write TOUCHFEAT_DEFAULT)\nTOUCHFEAT_RESET_CODE=7\n' >> "$CONF"
    grep -q '^TOUCHFEAT_DEFAULT=' "$CONF" 2>/dev/null || printf 'TOUCHFEAT_DEFAULT=0\n' >> "$CONF"
    grep -q '^TOUCH480_DEFAULT=' "$CONF" 2>/dev/null || printf '# touch IC rate written when the game is gone (240 or 480; the module writes 0 for 240)\nTOUCH480_DEFAULT=240\n' >> "$CONF"
    echo "CONF_REV=6" >> "$CONF"
  fi
  . "$CONF" 2>/dev/null

  ZRAM_GB=$(num "$ZRAM_GB" 6)
  ZRAM_STREAMS=$(num "$ZRAM_STREAMS" 4)
  SWAPPINESS=$(num "$SWAPPINESS" 100)
  VFS_CACHE_PRESSURE=$(num "$VFS_CACHE_PRESSURE" 100)
  MIN_FREE_KB=$(num "$MIN_FREE_KB" 24576)
  GAME_MIN_FREE_KB=$(num "$GAME_MIN_FREE_KB" 32768)
  DIRTY_RATIO=$(num "$DIRTY_RATIO" 15)
  DIRTY_BG_RATIO=$(num "$DIRTY_BG_RATIO" 5)
  PAGE_CLUSTER=$(num "$PAGE_CLUSTER" 0)
  ENFORCE_INTERVAL=$(num "$ENFORCE_INTERVAL" 10)
  [ "$ENFORCE_INTERVAL" -ge 3 ] || ENFORCE_INTERVAL=3
  ENFORCE_WATCH=$(num "$ENFORCE_WATCH" 900)
  [ "$ENFORCE_WATCH" -ge 1 ] || ENFORCE_WATCH=1
  case $ENFORCE_MODE in auto|loop|once) ;; *) ENFORCE_MODE=auto ;; esac
  WATERMARK_SCALE_FACTOR=$(num "$WATERMARK_SCALE_FACTOR" 100)
  GAME_SWAPPINESS=$(num "$GAME_SWAPPINESS" 60)
  GAME_VFS_CACHE_PRESSURE=$(num "$GAME_VFS_CACHE_PRESSURE" 100)
  GAME_WATERMARK_SCALE_FACTOR=$(num "$GAME_WATERMARK_SCALE_FACTOR" 120)
  VM_POLL=$(num "$VM_POLL" 2)
  [ "$VM_POLL" -ge 1 ] || VM_POLL=1
  VM_CONFIRM=$(num "$VM_CONFIRM" 2)
  [ "$VM_CONFIRM" -ge 1 ] || VM_CONFIRM=1
  DIRTY_WRITEBACK_CS=$(num "$DIRTY_WRITEBACK_CS" 1500)
  DIRTY_EXPIRE_CS=$(num "$DIRTY_EXPIRE_CS" 500)
  SWAPFILE_MB=$(num "$SWAPFILE_MB" 0)
  SWAPFILE_RESERVE_MB=$(num "$SWAPFILE_RESERVE_MB" 4096)
  CODEC_ENABLE=$(num "$CODEC_ENABLE" 1)
  CODEC_POLL=$(num "$CODEC_POLL" 30)
  [ "$CODEC_POLL" -ge 5 ] || CODEC_POLL=5
  CODEC_RECHECK=$(num "$CODEC_RECHECK" 0)
  CODEC_FALLBACK=$(num "$CODEC_FALLBACK" 0)
  [ -n "$ZRAM_ALGO" ] || ZRAM_ALGO="lz4kd lz4"

  THERMAL_CTL=$(num "$THERMAL_CTL" 1)
  THERMAL_POLL=$(num "$THERMAL_POLL" 2)
  [ "$THERMAL_POLL" -ge 1 ] || THERMAL_POLL=1
  THERMAL_RESTORE_MISS=$(num "$THERMAL_RESTORE_MISS" 3)
  [ "$THERMAL_RESTORE_MISS" -ge 1 ] || THERMAL_RESTORE_MISS=1
  THERMAL_PRECHECK=$(num "$THERMAL_PRECHECK" 1)
  THERMAL_ADJ_MAX=$(num "$THERMAL_ADJ_MAX" 100)
  THERMAL_RELEASE=$(num "$THERMAL_RELEASE" 1)
  THERMAL_RELEASE_GPU=$(num "$THERMAL_RELEASE_GPU" 1)
  case $THERMAL_DETECT in adj|focus) ;; *) THERMAL_DETECT=adj ;; esac
  [ -n "$THERMAL_DAEMONS" ] || THERMAL_DAEMONS="mi_thermald thermald"

  NET_ENABLE=$(num "$NET_ENABLE" 1)
  NET_POLL=$(num "$NET_POLL" 2)
  [ "$NET_POLL" -ge 1 ] || NET_POLL=1
  NET_CONFIRM=$(num "$NET_CONFIRM" 2)
  [ "$NET_CONFIRM" -ge 1 ] || NET_CONFIRM=1
  NET_ADJ_MAX=$(num "$NET_ADJ_MAX" 0)
  NET_CONFIRM_FG=$(num "$NET_CONFIRM_FG" 1)
  NET_BOOT_DELAY=$(num "$NET_BOOT_DELAY" 45)
  NET_WRITE_PRESET=$(num "$NET_WRITE_PRESET" 1)
  case $NET_DEFAULT in game|download|streaming|social|browsing|outdoor|default) ;; 'social media') NET_DEFAULT=social ;; *) NET_DEFAULT=download ;; esac
  [ -n "$NET_ORDER" ] || NET_ORDER="streaming social browsing outdoor download"
  [ -n "$PINGPIMP_DIR" ] || PINGPIMP_DIR=/data/adb/modules/PingPimp
  BOOST_BIND=$(num "$BOOST_BIND" 0)
  TOUCH480_ENABLE=$(num "$TOUCH480_ENABLE" 1)
  TOUCH480_RATE=$(num "$TOUCH480_RATE" 480)
  TOUCH480_DEFAULT=$(num "$TOUCH480_DEFAULT" 240)
  [ -n "$TOUCH480_NODE" ] || TOUCH480_NODE=/sys/devices/platform/goodix_ts.0/switch_report_rate
  TOUCH_ENABLE=$(num "$TOUCH_ENABLE" 1)
  TOUCH_BOOT_DELAY=$(num "$TOUCH_BOOT_DELAY" 15)
  TOUCH_POLL=$(num "$TOUCH_POLL" 1)
  [ "$TOUCH_POLL" -ge 1 ] || TOUCH_POLL=1
  TOUCH_MISS=$(num "$TOUCH_MISS" 1)
  [ "$TOUCH_MISS" -ge 1 ] || TOUCH_MISS=1
  TOUCH_RESTORE=$(num "$TOUCH_RESTORE" 1)
  TOUCH_GET_CODE=$(num "$TOUCH_GET_CODE" 1)
  TOUCH_SET_CODE=$(num "$TOUCH_SET_CODE" 9)
  TOUCH_DISPLAY=$(num "$TOUCH_DISPLAY" 0)
  [ -n "$TOUCH_DEFAULTS" ] || TOUCH_DEFAULTS="0:0 1:0 2:3 3:2 4:2 5:2 6:1 7:2"
  TOUCHFEAT_ENABLE=$(num "$TOUCHFEAT_ENABLE" 1)
  TOUCHFEAT_VALUE=$(num "$TOUCHFEAT_VALUE" 1)
  TOUCHFEAT_DEFAULT=$(num "$TOUCHFEAT_DEFAULT" 0)
  TOUCHFEAT_RESET_CODE=$(num "$TOUCHFEAT_RESET_CODE" "")
  # feature IDs: a number, or empty (= switch skipped)
  TOUCHFEAT_ID=$(num "$TOUCHFEAT_ID" "")
  [ -n "$TOUCH_MODES" ] || TOUCH_MODES="0:1 1:1 2:4 3:2 4:2 5:2 6:1 7:2"
}
