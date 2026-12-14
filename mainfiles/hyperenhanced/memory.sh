#!/system/bin/sh
# Memory manager. Order of preference:
#   physical RAM  ->  zram (prio 100)  ->  swapfile (lowest prio, overflow only)
# zram absorbs pressure; the storage swapfile is only touched once zram is full.
# VM values (swappiness, vfs_cache_pressure, watermark_scale_factor) have two profiles:
#   normal = SWAPPINESS / VFS_CACHE_PRESSURE / WATERMARK_SCALE_FACTOR, written once after boot and used
#            for every app that is not a game
#   game   = GAME_* values, written while a package from the [game] section of games.txt is active
#            (same game_hit detection net.sh uses), and replaced by the normal values when it is gone
# ENFORCE_MODE=auto watches the current profile's values for ENFORCE_WATCH seconds after boot and stops
# if nothing else changed them (loop = always enforce, once = never). Profile switching always stays on.

MODDIR=${XU_MODDIR:-${0%/*}}
. "$MODDIR/lib.sh"
load_conf

# paths are overridable so the logic can be tested off-device
PSWAPS=${XU_SWAPS:-/proc/swaps}
MEMINFO=${XU_MEMINFO:-/proc/meminfo}
VM=${XU_VM:-/proc/sys/vm}
ZSYS=${XU_ZSYS:-/sys/block/zram0}
ZDEV=${XU_ZDEV:-/dev/block/zram0}
BLK=${XU_BLK:-/sys/block}
SWAPFILE=$DATA/swapfile

L() { log memory "$@"; }

LOWPRIO=""
command -v nice   >/dev/null 2>&1 && LOWPRIO="nice -n 19"
command -v ionice >/dev/null 2>&1 && LOWPRIO="ionice -c 3 $LOWPRIO"

# ---------- helpers ----------

# write only when the value differs (read is a shell builtin: no cat process)
wr() {
  [ -w "$1" ] || return 1
  _wc=""
  read -r _wc 2>/dev/null < "$1"
  [ "$_wc" = "$2" ] && return 0
  echo "$2" > "$1" 2>/dev/null
}

# swap_field <filename-glob> <size|used|prio>  (reads /proc/swaps)
swap_field() {
  while read -r _f _t _s _u _p _; do
    case $_f in
      $1)
        case $2 in size) echo "$_s" ;; used) echo "$_u" ;; prio) echo "$_p" ;; esac
        return 0 ;;
    esac
  done < "$PSWAPS"
  return 1
}

mem_avail_kb() {
  while read -r _k _v _; do
    [ "$_k" = "MemAvailable:" ] && { echo "$_v"; return 0; }
  done < "$MEMINFO"
  echo 0
}

free_data_mb() {
  set -- $(df -Pk /data 2>/dev/null | tail -n 1)
  case $4 in ''|*[!0-9]*) set -- $(df -k /data 2>/dev/null | tail -n 1) ;; esac
  case $4 in ''|*[!0-9]*) echo -1; return ;; esac
  echo $(( $4 / 1024 ))
}

current_algo() {
  sed -n 's/.*\[\(.*\)\].*/\1/p' "$ZSYS/comp_algorithm" 2>/dev/null
}

# ---------- zram ----------

setup_zram() {
  [ -d "$ZSYS" ] || { L "[ZRAM] $ZSYS not found, skipping"; return 1; }

  want=$((ZRAM_GB * 1073741824))
  have=$(cat "$ZSYS/disksize" 2>/dev/null)
  list=$(tr -d '[]' < "$ZSYS/comp_algorithm" 2>/dev/null)
  cur=$(current_algo)

  algo=""
  for a in $ZRAM_ALGO; do
    case " $list " in *" $a "*) algo=$a; break ;; esac
  done
  if [ -z "$algo" ]; then
    algo=$cur
    L "[ZRAM] none of '$ZRAM_ALGO' supported (kernel has: $list), keeping $cur"
  fi

  used=$(swap_field "*zram0" used)
  if [ -n "$used" ]; then
    if [ "$have" = "$want" ] && [ "$cur" = "$algo" ]; then
      L "[ZRAM] already ${ZRAM_GB}G/$algo, leaving it untouched"
      return 0
    fi
    # swapoff pushes every swapped page back into RAM: only do it when that fits
    avail=$(mem_avail_kb)
    if [ "$used" -gt $((avail / 2)) ]; then
      L "[ZRAM] ${used}kB swapped but only ${avail}kB available, not resetting"
      return 1
    fi
    swapoff "$ZDEV" >/dev/null 2>&1 || { L "[ZRAM] swapoff failed, leaving as is"; return 1; }
  fi

  if ! echo 1 > "$ZSYS/reset" 2>/dev/null; then
    L "[ZRAM] reset failed, re-enabling previous zram"
    swapon "$ZDEV" >/dev/null 2>&1
    return 1
  fi

  [ -n "$algo" ] && echo "$algo" > "$ZSYS/comp_algorithm" 2>/dev/null
  [ -f "$ZSYS/max_comp_streams" ] && echo "$ZRAM_STREAMS" > "$ZSYS/max_comp_streams" 2>/dev/null

  if ! echo "$want" > "$ZSYS/disksize" 2>/dev/null; then
    L "[ZRAM] could not set disksize $want, restoring $have"
    echo "$have" > "$ZSYS/disksize" 2>/dev/null
  fi

  mkswap "$ZDEV" >/dev/null 2>&1
  if swapon -p 100 "$ZDEV" >/dev/null 2>&1 || swapon "$ZDEV" >/dev/null 2>&1; then
    L "[ZRAM] active: size=$(cat "$ZSYS/disksize") algo=$(current_algo) prio=$(swap_field "*zram0" prio)"
  else
    L "[ZRAM] swapon FAILED"
    return 1
  fi
}

# ---------- VM / IO ----------

# P_* = the values currently wanted (also what the enforcer defends). A watermark value of 0 means
# "the ROM's own value", read once before the first write.
P_SWAP=""
P_VFS=""
P_WM=""
P_MINFREE=""
CUR_PROFILE=""
WM_ORIG=""
MF_ORIG=""

# set_profile normal|game -> fills P_*, remembers the profile for action.sh
set_profile() {
  case $1 in
    game) P_SWAP=$GAME_SWAPPINESS; P_VFS=$GAME_VFS_CACHE_PRESSURE; _wm=$GAME_WATERMARK_SCALE_FACTOR; _mf=$GAME_MIN_FREE_KB ;;
    *)    P_SWAP=$SWAPPINESS;      P_VFS=$VFS_CACHE_PRESSURE;      _wm=$WATERMARK_SCALE_FACTOR;      _mf=$MIN_FREE_KB ;;
  esac
  if [ "$_mf" -gt 0 ]; then P_MINFREE=$_mf; else P_MINFREE=$MF_ORIG; fi
  if [ "$_wm" -gt 0 ]; then P_WM=$_wm; else P_WM=$WM_ORIG; fi
  CUR_PROFILE=$1
  echo "$1" > "$DATA/vm.profile" 2>/dev/null
}

write_profile() {
  wr "$VM/swappiness"         "$P_SWAP"
  wr "$VM/vfs_cache_pressure" "$P_VFS"
  [ -n "$P_WM" ] && wr "$VM/watermark_scale_factor" "$P_WM"
  [ -n "$P_MINFREE" ] && wr "$VM/min_free_kbytes" "$P_MINFREE"
  return 0
}

vm_values() {
  echo "swappiness=$(cat "$VM/swappiness" 2>/dev/null) vfs=$(cat "$VM/vfs_cache_pressure" 2>/dev/null) watermark_scale=$(cat "$VM/watermark_scale_factor" 2>/dev/null) min_free_kb=$(cat "$VM/min_free_kbytes" 2>/dev/null)"
}

# boot: normal profile + the values that never change with the app
apply_vm() {
  WM_ORIG=$(cat "$VM/watermark_scale_factor" 2>/dev/null)
  MF_ORIG=$(cat "$VM/min_free_kbytes" 2>/dev/null)
  set_profile normal
  write_profile
  wr "$VM/page-cluster"               "$PAGE_CLUSTER"
  wr "$VM/dirty_ratio"                "$DIRTY_RATIO"
  wr "$VM/dirty_background_ratio"     "$DIRTY_BG_RATIO"
  wr "$VM/dirty_writeback_centisecs"  "$DIRTY_WRITEBACK_CS"
  wr "$VM/dirty_expire_centisecs"     "$DIRTY_EXPIRE_CS"
  echo 1 > "$VM/compact_memory" 2>/dev/null
  L "[VM] normal: $(vm_values) page-cluster=$(cat "$VM/page-cluster" 2>/dev/null) (game profile: swappiness=$GAME_SWAPPINESS vfs=$GAME_VFS_CACHE_PRESSURE watermark_scale=$GAME_WATERMARK_SCALE_FACTOR min_free_kb=$GAME_MIN_FREE_KB)"
}

# app switch: only the three per-app values are written (no compaction, no dirty/page-cluster)
switch_profile() {
  set_profile "$1"
  write_profile
  L "[PROFILE] $1${fg:+ ($fg)}: $(vm_values)"
}

tune_io() {
  for d in "$BLK"/*; do
    n=${d##*/}
    case $n in sd*|mmcblk*|nvme*|dm-*) ;; *) continue ;; esac
    q=$d/queue
    [ -n "$READ_AHEAD_KB" ] && wr "$q/read_ahead_kb" "$READ_AHEAD_KB"
    if [ -n "$IO_SCHEDULER" ] && [ -f "$q/scheduler" ]; then
      case " $(tr -d '[]' < "$q/scheduler") " in
        *" $IO_SCHEDULER "*) echo "$IO_SCHEDULER" > "$q/scheduler" 2>/dev/null ;;
      esac
    fi
  done
}

# ---------- swapfile (last-resort overflow) ----------

setup_swapfile() {
  if [ "$SWAPFILE_MB" -le 0 ]; then
    if [ -f "$SWAPFILE" ]; then
      swapoff "$SWAPFILE" >/dev/null 2>&1
      rm -f "$SWAPFILE"
      L "[SWAP] disabled in config, swapfile removed"
    fi
    return 0
  fi

  if [ -f "$DATA/swapfile.unsupported" ]; then
    L "[SWAP] marked unsupported on this kernel/fs (delete $DATA/swapfile.unsupported to retry)"
    return 1
  fi

  want_bytes=$((SWAPFILE_MB * 1048576))

  if [ -f "$SWAPFILE" ] && [ "$(stat -c %s "$SWAPFILE" 2>/dev/null)" != "$want_bytes" ]; then
    L "[SWAP] size changed in config, recreating"
    swapoff "$SWAPFILE" >/dev/null 2>&1
    rm -f "$SWAPFILE"
  fi

  if [ ! -f "$SWAPFILE" ]; then
    free=$(free_data_mb)
    need=$((SWAPFILE_MB + SWAPFILE_RESERVE_MB))
    if [ "$free" -lt "$need" ]; then
      L "[SWAP] not creating swapfile: ${free}MB free on /data, need ${need}MB (file + reserve)"
      return 1
    fi
    tmp=$SWAPFILE.tmp
    rm -f "$tmp"
    L "[SWAP] creating ${SWAPFILE_MB}MB swapfile (one-time write)"
    $LOWPRIO dd if=/dev/zero of="$tmp" bs=1M count="$SWAPFILE_MB" >/dev/null 2>&1
    chmod 600 "$tmp"
    if [ "$(stat -c %s "$tmp" 2>/dev/null)" != "$want_bytes" ]; then
      L "[SWAP] dd did not finish, aborting"
      rm -f "$tmp"
      return 1
    fi
    mkswap "$tmp" >/dev/null 2>&1 || { L "[SWAP] mkswap failed"; rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$SWAPFILE"
  fi

  if [ -n "$(swap_field "$SWAPFILE" size)" ]; then
    L "[SWAP] already active"
    return 0
  fi

  # no -p: the kernel hands out the lowest automatic priority, below zram's 100
  if swapon "$SWAPFILE" >/dev/null 2>&1; then
    L "[SWAP] active as overflow, prio=$(swap_field "$SWAPFILE" prio)"
  else
    L "[SWAP] swapon failed (fs/kernel does not allow swapfiles here), removing file"
    rm -f "$SWAPFILE"
    : > "$DATA/swapfile.unsupported"
    return 1
  fi
}

# ---------- enforcement ----------

LOGN=0
SWFAIL=0
DRIFT=0

enforce_one() {   # <vm file> <value>
  _cur=""
  read -r _cur 2>/dev/null < "$VM/$1"
  [ -n "$_cur" ] && [ "$_cur" != "$2" ] || return 0
  echo "$2" > "$VM/$1" 2>/dev/null
  DRIFT=1
  LOGN=$((LOGN + 1))
  if [ "$LOGN" -le 20 ] || [ $((LOGN % 100)) -eq 0 ]; then
    L "[ENFORCE] $1 $_cur -> $2 (#$LOGN)"
  fi
}

# the swapfile must always sit below zram; only the swapfile is ever re-added
# one pass over /proc/swaps, no process: SW_ZP = zram0 priority, SW_SP / SW_SU = swapfile priority / used kB
swap_scan() {
  SW_ZP=""; SW_SP=""; SW_SU=""
  while read -r _f _t _s _u _p _; do
    case $_f in
      *zram0) SW_ZP=$_p ;;
      "$SWAPFILE") SW_SP=$_p; SW_SU=$_u ;;
    esac
  done < "$PSWAPS"
}

fix_swap_order() {
  swap_scan
  zp=$SW_ZP
  sp=$SW_SP
  [ -n "$zp" ] && [ -n "$sp" ] || return 0
  [ "$sp" -ge "$zp" ] || return 0
  [ "$SWFAIL" -lt 5 ] || return 0

  used=$SW_SU
  avail=$(mem_avail_kb)
  if [ "${used:-0}" -gt $((avail / 2)) ]; then
    SWFAIL=$((SWFAIL + 1))
    L "[ORDER] swapfile prio $sp >= zram $zp but it holds too much to re-add safely"
    return 0
  fi
  swapoff "$SWAPFILE" >/dev/null 2>&1
  if swapon "$SWAPFILE" >/dev/null 2>&1; then
    L "[ORDER] fixed: zram prio $zp, swapfile prio $(swap_field "$SWAPFILE" prio)"
  else
    SWFAIL=$((SWFAIL + 1))
    L "[ORDER] swapfile re-add failed"
  fi
}

enforce_once() {
  enforce_one swappiness         "$P_SWAP"
  enforce_one vfs_cache_pressure "$P_VFS"
  enforce_one page-cluster       "$PAGE_CLUSTER"
  [ -n "$P_WM" ] && enforce_one watermark_scale_factor "$P_WM"
  [ -n "$P_MINFREE" ] && enforce_one min_free_kbytes "$P_MINFREE"
  fix_swap_order
}

# ---------- game / normal watcher ----------

VM_WANT=""
VM_SEEN=0
VM_ENF=1
VM_WAITED=0
VM_SINCE=0
VM_DRIFTSEEN=0

vm_init() {
  VM_WANT=""
  VM_SEEN=0
  VM_WAITED=0
  VM_SINCE=0
  VM_DRIFTSEEN=0
  VM_ENF=1
  [ "$ENFORCE_MODE" = once ] && VM_ENF=0
  [ "$ENFORCE_MODE" = once ] && L "[ENFORCE] mode=once: no enforcing, only game/normal switching"
}

# one check: target profile by the app in front (game_hit = the detection net.sh uses for its
# "game" preset), switched only after VM_CONFIRM identical checks, then the enforcement timer
vm_tick() {
  if game_hit; then _target=game; else _target=normal; fi
  if [ "$_target" = "$CUR_PROFILE" ]; then
    VM_WANT=""; VM_SEEN=0
  elif [ "$_target" = "$VM_WANT" ]; then
    VM_SEEN=$((VM_SEEN + 1))
  else
    VM_WANT=$_target; VM_SEEN=1
  fi
  if [ -n "$VM_WANT" ] && [ "$VM_SEEN" -ge "$VM_CONFIRM" ]; then
    switch_profile "$VM_WANT"
    VM_WANT=""; VM_SEEN=0
  fi

  [ "$VM_ENF" = 1 ] || return 0
  VM_SINCE=$((VM_SINCE + VM_POLL))
  VM_WAITED=$((VM_WAITED + VM_POLL))
  if [ "$VM_SINCE" -ge "$ENFORCE_INTERVAL" ]; then
    VM_SINCE=0
    DRIFT=0
    enforce_once
    if [ "$DRIFT" = 1 ] && [ "$VM_DRIFTSEEN" = 0 ]; then
      VM_DRIFTSEEN=1
      [ "$ENFORCE_MODE" = auto ] && L "[ENFORCE] something changed the values -> enforcing stays on"
    fi
  fi
  if [ "$ENFORCE_MODE" = auto ] && [ "$VM_DRIFTSEEN" = 0 ] && [ "$VM_WAITED" -ge "$ENFORCE_WATCH" ]; then
    L "[ENFORCE] values untouched for ${VM_WAITED}s -> enforcing stopped, game/normal switching continues"
    VM_ENF=0
  fi
}

vm_loop() {
  vm_init
  L "[WATCH] game/normal VM watcher started (poll ${VM_POLL}s, confirm $VM_CONFIRM, detect=$THERMAL_DETECT, enforce=$ENFORCE_MODE)"
  while :; do
    vm_tick
    [ -n "$XU_ONCE" ] && break
    sleep "$VM_POLL"
  done
}

main() {
  single_instance memory
  wait_boot
  sleep "${XU_SLEEP:-20}"
  L "=== boot: memory manager started (enforce=$ENFORCE_MODE) ==="
  setup_zram
  apply_vm
  tune_io
  ( setup_swapfile ) &
  vm_loop
  wait
}

[ -n "$XU_SOURCE_ONLY" ] && return 0
main
