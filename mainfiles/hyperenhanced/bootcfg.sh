#!/system/bin/sh
# After boot: logs whether the stock boost config path now shows our file (injected by the
# metamodule, or bind-mounted when BOOST_BIND=1).
MODDIR=${XU_MODDIR:-${0%/*}}
. "$MODDIR/lib.sh"
SRC=$MODDIR/../system/vendor/etc/thermalbreakboostconfig.xml
DST=${XU_DST:-/vendor/etc/thermalbreakboostconfig.xml}
[ -f "$SRC" ] || exit 0
wait_boot
sleep "${XU_SLEEP:-20}"
if cmp -s "$SRC" "$DST"; then
  log mount "boost config active: $DST matches the module file"
else
  log mount "boost config NOT active: $DST differs from the module file (metamodule did not inject it), falling back to a bind mount"
  XU_FORCE_BIND=1 XU_MODDIR=$MODDIR sh "$MODDIR/post-fs-data.sh"
  if cmp -s "$SRC" "$DST"; then log mount "boost config active after bind mount"; else log mount "boost config still NOT active, see mount.log"; fi
fi
