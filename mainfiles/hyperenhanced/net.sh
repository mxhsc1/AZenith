#!/system/bin/sh
# Network presets by the app in front. PingPimp is an app now with no command or broadcast a script
# can call, so this script applies the same sysctl presets itself (the values are copied from the
# app's PresetTable):
#   [game] (games.txt)  -> game      (same detection as thermal.sh / touch.sh)
#   [streaming] ...     -> streaming, social, browsing, outdoor, download (NET_ORDER)
#   anything else       -> NET_DEFAULT (download)
# Only the 25 sysctl values of the preset table are written. TCP congestion control (bbr and friends),
# Wi-Fi low-latency mode and the app's extra toggles (NIC offload, IRQ affinity, ksoftirqd boost, traffic
# control, DNS, firewall) are never touched. If the app's Smart Auto is ON this script does nothing.
# The app also re-applies its own saved preset once at boot; this script checks two sysctls every poll
# and re-applies when something else changed them.
MODDIR=${XU_MODDIR:-${0%/*}}
. "$MODDIR/lib.sh"
load_conf

L() { log net "$@"; }

if [ "$NET_ENABLE" != 1 ]; then
  L "disabled in config.conf (NET_ENABLE=0)"
  exit 0
fi

SYS=${XU_SYS:-/proc/sys}
APP_PREFS=${XU_PREFS:-/data/data/org.pingpimp/shared_prefs/pingpimp.xml}
ORIG=$DATA/net_orig.txt

KEYS="net/core/netdev_max_backlog net/core/netdev_budget net/core/netdev_budget_usecs net/core/rmem_default net/core/rmem_max net/core/wmem_default net/core/wmem_max net/ipv4/tcp_slow_start_after_idle net/ipv4/tcp_moderate_rcvbuf net/ipv4/tcp_mtu_probing net/ipv4/tcp_rfc1337 net/ipv4/tcp_fastopen net/ipv4/tcp_reordering net/ipv4/tcp_ecn net/ipv4/tcp_tw_reuse net/ipv4/tcp_syn_retries net/ipv4/tcp_rmem net/ipv4/tcp_wmem net/ipv4/tcp_mem net/ipv4/udp_rmem_min net/ipv4/udp_wmem_min net/ipv4/tcp_notsent_lowat net/ipv4/tcp_max_reordering net/ipv4/tcp_adv_win_scale net/ipv4/tcp_fin_timeout"
# values per preset, ';'-separated, same order as KEYS (copied from the app's PresetTable)
tbl() {
  case $1 in
    game) echo '1000;6000;2000;131072;524288;131072;524288;0;1;1;1;3;5;0;1;2;4096 87380 2097152;4096 16384 1048576;8192 16384 24576;32768;32768;131072;100;1;10' ;;
    download) echo '16384;16384;2000;524288;16777216;524288;16777216;0;1;1;1;3;3;1;1;5;4096 87380 16777216;4096 65536 16777216;131072 262144 393216;16384;16384;4294967295;300;2;30' ;;
    streaming) echo '8192;8192;2000;262144;8388608;262144;8388608;0;1;1;1;3;3;0;1;3;4096 87380 8388608;4096 65536 4194304;65536 131072 196608;32768;32768;131072;200;1;20' ;;
    social) echo '2048;4096;2000;131072;524288;131072;524288;0;1;1;1;3;3;0;1;3;4096 65536 524288;4096 65536 262144;16384 32768 49152;16384;16384;32768;300;1;15' ;;
    outdoor) echo '4096;8000;2000;262144;2097152;262144;2097152;1;1;1;1;3;10;0;1;5;4096 87380 2097152;4096 65536 1048576;32768 65536 98304;16384;16384;65536;600;1;30' ;;
  esac
}


cur=""
want=""
seen=0
warned=0
drift=0
drift_hold=0
EXP_B=""      # expected netdev_max_backlog / tcp_rmem of the preset in `cur` (cached, see set_expect)
EXP_R=""

# PROCESS COUNT: every poll of v1.6.1 started ~130 processes (games.txt parsed with tr/sed pipelines,
# one pidof per listed package, nested $( ) in norm/expected, grep for the app's Smart Auto flag).
# Now: games.txt is cached (lib.sh), the presets are compared against cached values, the app flag is
# cached by file time, and a poll with no listed app running costs two pidof calls.

# ---------- helpers ----------

# table_of <preset> -> the sysctl table the preset uses (browsing shares social)
table_of() {
  case $1 in
    browsing) echo social ;;
    *) echo "$1" ;;
  esac
}

# norm_v <string> -> _nv = whitespace collapsed (the kernel prints tcp_rmem with tabs). No process.
norm_v() {
  _nv=""
  for _w in $1; do _nv="$_nv $_w"; done
  _nv=${_nv# }
}

# set_expect <preset> -> EXP_B / EXP_R = the two values state_ok compares (key 1 and key 17)
set_expect() {
  _t=$(tbl "$(table_of "$1")")
  _o=$IFS; IFS=';'; set -- $_t; IFS=$_o
  EXP_B=$1
  shift 16
  EXP_R=$1
}

# remember what the phone had before the first write (used by the "default" target)
snapshot_orig() {
  [ -f "$ORIG" ] && return 0
  : > "$ORIG.tmp"
  for _k in $KEYS; do
    _v=""
    read -r _v < "$SYS/$_k" 2>/dev/null || continue
    norm_v "$_v"
    echo "$_k=$_nv" >> "$ORIG.tmp"
  done
  mv -f "$ORIG.tmp" "$ORIG"
  L "[SNAP] original sysctl values saved ($(wc -l < "$ORIG") keys)"
}

wr() {   # <file> <value> -> write only when different; return 0 on success/no-op
  [ -w "$1" ] || return 1
  _c=""
  read -r _c < "$1" 2>/dev/null
  norm_v "$_c"
  [ "$_nv" = "$2" ] && return 0
  echo "$2" > "$1" 2>/dev/null
}

apply_table() {
  _vals=$(tbl "$(table_of "$1")")
  [ -n "$_vals" ] || return 1
  _o=$IFS; IFS=';'; set -- $_vals; IFS=$_o
  _i=0; _miss=0
  for _k in $KEYS; do
    _i=$((_i + 1))
    eval "_v=\${$_i}"
    wr "$SYS/$_k" "$_v" || _miss=$((_miss + 1))
  done
  [ "$_miss" -lt 25 ]
}

apply_orig() {
  [ -f "$ORIG" ] || return 1
  while IFS= read -r _l; do
    _k=${_l%%=*}
    _v=${_l#*=}
    wr "$SYS/$_k" "$_v"
  done < "$ORIG"
  return 0
}

# ---------- app state ----------

# the app's own Smart Auto. The prefs file is read only when it changed (file time against a stamp,
# builtins only); v1.6.1 ran grep on it every poll.
_AP_STAMP=$DATA/.stamp.net.prefs
_AP_STATE=0
_AP_LOADED=0
app_auto_on() {
  if [ ! -f "$APP_PREFS" ]; then
    _AP_LOADED=0
    return 1
  fi
  if [ "$_AP_LOADED" != 1 ] || [ ! "$_AP_STAMP" -nt "$APP_PREFS" ]; then
    : > "$_AP_STAMP" 2>/dev/null
    _AP_STATE=0
    while IFS= read -r _al || [ -n "$_al" ]; do
      case $_al in *'name="auto_mode" value="true"'*) _AP_STATE=1; break ;; esac
    done < "$APP_PREFS"
    _AP_LOADED=1
  fi
  [ "$_AP_STATE" = 1 ]
}

# ---------- presets ----------

apply_preset() {
  _p=$1
  snapshot_orig
  case $_p in
    default)
      apply_orig || apply_table download ;;
    *)
      apply_table "$_p" || { L "preset $_p: no sysctl could be written"; return 1; } ;;
  esac
  [ "$_p" = default ] || set_expect "$_p"
  L "preset -> $_p${net_app:+ ($net_app)}"
  return 0
}

# true when the two watched sysctls still match what the current preset wrote (no process started)
state_ok() {
  [ "$cur" = default ] && return 0
  _b=""; _r=""
  read -r _b < "$SYS/net/core/netdev_max_backlog" 2>/dev/null
  read -r _r < "$SYS/net/ipv4/tcp_rmem" 2>/dev/null
  norm_v "$_b"; _b=$_nv
  norm_v "$_r"; _r=$_nv
  [ "$_b" = "$EXP_B" ] && [ "$_r" = "$EXP_R" ]
}

# ---------- app detection ----------

# pkg_focused "<pkgs>"  -> 0 if a process of one of them has oom_score_adj <= NET_ADJ_MAX
# and (NET_CONFIRM_FG=1) the foreground package really is that app. Some apps (Instagram here)
# keep adj 0 while another app is on top, so the adj alone is only a candidate. The dumpsys
# call happens only when a candidate exists, once per check (fgd/fgc).
pkg_focused() {
  for _g in $1; do
    for _pid in $(pidof "$_g" 2>/dev/null); do
      _adj=""
      read -r _adj 2>/dev/null < "${XU_PROC:-/proc}/$_pid/oom_score_adj"
      case $_adj in ''|*[!0-9-]*) continue ;; esac
      [ "$_adj" -le "$NET_ADJ_MAX" ] || continue
      if [ "$NET_CONFIRM_FG" = 1 ]; then
        if [ "$fgd" != 1 ]; then
          fg_get
          fgc=$FGP
          fgd=1
        fi
        [ "$fgc" = "$_g" ] || continue
      fi
      net_app=$_g
      return 0
    done
  done
  return 1
}

# decide -> sets target and net_app
decide() {
  net_app=""
  fgc=""
  fgd=0
  # one pidof for every listed package (games and all sections): nothing alive = default preset
  build_gamelist
  _all=$GAMELIST
  for _s in $NET_ORDER; do
    sect_get "$_s"
    _all="$_all $SECT_R"
  done
  set -f
  _any=$(pidof $_all 2>/dev/null)
  set +f
  if [ -z "$_any" ]; then
    GAME_LAST=""
    target=$NET_DEFAULT
    return 0
  fi
  if game_hit; then
    target=game
    net_app=$fg
    return 0
  fi
  # a listed app is only a candidate when one of its processes has adj <= NET_ADJ_MAX; look at the pids
  # pidof already returned before resolving package names one by one
  _cand=0
  for _pid in $_any; do
    _adj=""
    read -r _adj 2>/dev/null < "${XU_PROC:-/proc}/$_pid/oom_score_adj"
    case $_adj in ''|*[!0-9-]*) continue ;; esac
    if [ "$_adj" -le "$NET_ADJ_MAX" ]; then
      _cand=1
      break
    fi
  done
  if [ "$_cand" = 1 ]; then
    for _s in $NET_ORDER; do
      sect_get "$_s"
      [ -n "$SECT_R" ] || continue
      if pkg_focused "$SECT_R"; then
        target=$_s
        return 0
      fi
    done
  fi
  target=$NET_DEFAULT
}

main() {
  single_instance net
  wait_boot
  sleep "${XU_SLEEP:-$NET_BOOT_DELAY}"
  L "=== net watcher started (default=$NET_DEFAULT, order: game $NET_ORDER, confirm=$NET_CONFIRM, boot delay ${NET_BOOT_DELAY}s) ==="
  while :; do
    if app_auto_on; then
      if [ "$warned" = 0 ]; then
        L "PingPimp Smart Auto is ON ($APP_PREFS): not switching. Turn Smart Auto off in the app."
        warned=1
      fi
      cur=""; want=""; seen=0
    else
      warned=0
      decide
      if [ "$target" = "$cur" ]; then
        want=""; seen=0
        # same preset, but did something else (the app's boot pass, a ROM service) change the values?
        if ! state_ok; then
          if [ "$drift_hold" -gt 0 ]; then
            drift_hold=$((drift_hold - 1))
          else
            drift=$((drift + 1))
            if [ "$drift" -le 10 ] || [ $((drift % 100)) -eq 0 ]; then L "[DRIFT] sysctls changed by something else, re-applying $cur (#$drift)"; fi
            apply_preset "$cur" >/dev/null
            if ! state_ok; then
              # the values do not stay (clamped by the kernel, or a second writer): do not rewrite 25
              # sysctls every poll, wait 30 polls before the next try
              drift_hold=30
              [ "$drift" -le 10 ] && L "[DRIFT] values do not stick after the write, next re-apply in 30 checks"
            fi
          fi
        else
          drift_hold=0
        fi
      elif [ "$target" = "$want" ]; then
        seen=$((seen + 1))
      else
        want=$target; seen=1
      fi
      if [ -n "$want" ] && [ "$seen" -ge "$NET_CONFIRM" ]; then
        apply_preset "$want" && cur=$want
        want=""; seen=0
        drift_hold=0
      fi
    fi
    [ -n "$XU_ONCE" ] && break
    sleep "$NET_POLL"
  done
}

[ -n "$XU_SOURCE_ONLY" ] && return 0
main
