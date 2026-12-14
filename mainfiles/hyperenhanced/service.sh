#!/system/bin/sh
# Boot entry point: starts the memory manager, codec watcher, thermal watcher, touch watcher
# (HAL modes + Game Turbo switch 10002 + 480 Hz report rate; writes nothing until a game opens)
# and network preset switcher.
MODDIR=${0%/*}
[ -f "$MODDIR/disable" ] && exit 0

# migrate config once, before the watchers start (v1.6.1: six watchers ran load_conf concurrently)
( XU_SOURCE_ONLY=1; . "$MODDIR/lib.sh"; load_conf ) >/dev/null 2>&1

sh "$MODDIR/memory.sh" >/dev/null 2>&1 &
sh "$MODDIR/codec.sh"  >/dev/null 2>&1 &
sh "$MODDIR/thermal.sh" >/dev/null 2>&1 &
sh "$MODDIR/touch.sh"   >/dev/null 2>&1 &
sh "$MODDIR/net.sh"     >/dev/null 2>&1 &
sh "$MODDIR/bootcfg.sh" >/dev/null 2>&1 &
exit 0
