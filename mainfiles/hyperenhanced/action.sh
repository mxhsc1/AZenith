#!/system/bin/sh
# KernelSU/APatch "Action" button: shows status and re-applies the codec once.
MODDIR=${0%/*}
. "$MODDIR/lib.sh"
load_conf

echo "== swap =="
cat /proc/swaps
echo
echo "zram algo : $(cat /sys/block/zram0/comp_algorithm 2>/dev/null)"
echo "VM profile now : $(cat "$DATA/vm.profile" 2>/dev/null)   (normal = every app, game = [game] section of games.txt)"
echo "swappiness      : $(cat /proc/sys/vm/swappiness)  (normal $SWAPPINESS / game $GAME_SWAPPINESS)"
echo "vfs cache       : $(cat /proc/sys/vm/vfs_cache_pressure)  (normal $VFS_CACHE_PRESSURE / game $GAME_VFS_CACHE_PRESSURE)"
echo "watermark scale : $(cat /proc/sys/vm/watermark_scale_factor)  (normal $WATERMARK_SCALE_FACTOR / game $GAME_WATERMARK_SCALE_FACTOR)   enforce: $ENFORCE_MODE"
echo "min_free_kbytes  : $(cat /proc/sys/vm/min_free_kbytes)  (normal $MIN_FREE_KB / game $GAME_MIN_FREE_KB)"
echo "dirty ratio/bg  : $(cat /proc/sys/vm/dirty_ratio)/$(cat /proc/sys/vm/dirty_background_ratio)  (want $DIRTY_RATIO/$DIRTY_BG_RATIO)"
echo
echo "== memory log =="
tail -n 8 "$DATA/memory.log" 2>/dev/null
echo
echo "== thermal =="
echo "mi_thermald: $(getprop init.svc.mi_thermald)   thermald: $(getprop init.svc.thermald)"
echo "foreground app: $(fg_pkg)   (put game packages in $DATA/games.txt)"
build_gamelist
for g in $GAMELIST; do
  pids=$(pidof "$g" 2>/dev/null)
  if [ -z "$pids" ]; then echo "  $g: not running"; continue; fi
  for pid in $pids; do echo "  $g: pid=$pid adj=$(cat /proc/$pid/oom_score_adj 2>/dev/null)"; done
done
tail -n 4 "$DATA/thermal.log" 2>/dev/null
echo
echo "== touch (nothing at boot, nothing read: game values written once, baseline written once) =="
echo "enabled: $TOUCH_ENABLE   game check every ${TOUCH_POLL}s   misses: $TOUCH_MISS   restore: $TOUCH_RESTORE"
echo "game modes: $TOUCH_MODES"
echo "baseline modes: $TOUCH_DEFAULTS"
echo "Game Turbo switch: id ${TOUCHFEAT_ID:-none} (enabled $TOUCHFEAT_ENABLE, value $TOUCHFEAT_VALUE, reset code ${TOUCHFEAT_RESET_CODE:-none}); 10001 and 10003 are not used"
echo "touch IC: enabled $TOUCH480_ENABLE   game ${TOUCH480_RATE}HZ   baseline ${TOUCH480_DEFAULT}HZ   now: $(cat "$TOUCH480_NODE" 2>/dev/null)"
echo "current modes (read now, only because you pressed this button):"
for _m in 0 1 2 3 4 5 6 7 8; do
  if hal_get "$_m"; then printf ' %s=%s' "$_m" "$HV"; else printf ' %s=?' "$_m"; fi
done
echo
service check vendor.xiaomi.hw.touchfeature.ITouchFeature/default 2>&1 | head -n 1
if [ -f "$DATA/touch.active" ]; then echo "a game session is active"; else echo "no game session active"; fi
tail -n 4 "$DATA/touch.log" 2>/dev/null
echo "(manual checks: su -c 'sh $MODDIR/touchcheck.sh')"
echo

echo "== network preset (PingPimp presets) =="
echo "enabled: $NET_ENABLE   default: $NET_DEFAULT   order: game $NET_ORDER   poll: ${NET_POLL}s   confirm: $NET_CONFIRM"
echo "foreground package: $(fg_pkg)"
echo "PingPimp app Smart Auto: $(grep -o 'name="auto_mode" value="[a-z]*"' /data/data/org.pingpimp/shared_prefs/pingpimp.xml 2>/dev/null || echo unknown)   (must be false)"
echo "netdev_max_backlog: $(cat /proc/sys/net/core/netdev_max_backlog)  tcp_rmem: $(cat /proc/sys/net/ipv4/tcp_rmem | tr '\t' ' ')  congestion: $(cat /proc/sys/net/ipv4/tcp_congestion_control)"
for _s in game $NET_ORDER; do echo "  [$_s] $(sect_pkgs "$_s" | tr '\n' ' ')"; done
tail -n 4 "$DATA/net.log" 2>/dev/null
echo
echo "== boost config =="
if [ -f "$MODDIR/../system/vendor/etc/thermalbreakboostconfig.xml" ]; then
  if cmp -s "$MODDIR/../system/vendor/etc/thermalbreakboostconfig.xml" /vendor/etc/thermalbreakboostconfig.xml; then
    echo "active: /vendor/etc/thermalbreakboostconfig.xml matches the module file (BOOST_BIND=$BOOST_BIND)"
  else
    echo "NOT active: /vendor/etc/thermalbreakboostconfig.xml differs from the module file"
  fi
else
  echo "no boost config in the module"
fi
tail -n 3 "$DATA/mount.log" 2>/dev/null
echo
echo "== codec =="
if [ -f "$MODDIR/codec.dex" ]; then
  CLASSPATH="$MODDIR/codec.dex" app_process /system/bin SetCodec 2>&1 | tail -n 6
else
  echo "codec.dex not installed"
fi
