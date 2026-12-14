#!/system/bin/sh
# The boost config (module system/vendor/etc/thermalbreakboostconfig.xml) is injected by your metamodule
# (NoMount / Hybrid Mount), so by default this script mounts nothing. bootcfg.sh falls back to a bind mount
# if the injection did not happen. BOOST_BIND=1 in config.conf: bind-mount it from here instead.

MODDIR=${XU_MODDIR:-${0%/*}}
SRC=$MODDIR/../system/vendor/etc/thermalbreakboostconfig.xml
DST=${XU_DST:-/vendor/etc/thermalbreakboostconfig.xml}
MOUNTS=${XU_MOUNTS:-/proc/mounts}
DATA=${XU_DATA:-/data/adb/hyperenhanced}
LOG=$DATA/mount.log

[ -f "$MODDIR/disable" ] && exit 0
[ -f "$SRC" ] || exit 0

mkdir -p "$DATA" 2>/dev/null
L() { echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"; }

BOOST_BIND=0
[ -f "$DATA/config.conf" ] && BOOST_BIND=$(sed -n 's/^BOOST_BIND=\([0-9]\).*/\1/p' "$DATA/config.conf" | tail -n 1)
[ -n "$XU_FORCE_BIND" ] && BOOST_BIND=1
if [ "$BOOST_BIND" != 1 ]; then
  L "BOOST_BIND=0: no mount from this module, the metamodule injects $DST"
  exit 0
fi

if [ ! -f "$DST" ]; then
  L "stock $DST does not exist - a bind mount needs an existing file, skipping"
  exit 0
fi
if grep -q " $DST " "$MOUNTS" 2>/dev/null; then
  L "$DST already mounted over, skipping"
  exit 0
fi
if ! chcon --reference="$DST" "$SRC" 2>>"$LOG"; then
  L "could not copy SELinux label from $DST, NOT mounting (daemons could be denied access)"
  exit 0
fi
chmod 644 "$SRC"
if mount --bind "$SRC" "$DST" 2>>"$LOG"; then
  L "mounted $SRC -> $DST"
else
  L "bind mount failed"
fi
exit 0
