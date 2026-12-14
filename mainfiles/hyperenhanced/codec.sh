#!/system/bin/sh
# Forces the connected A2DP device to LHDC V5 / 96 kHz / 900 kbps by running
# SetCodec (codec.dex) as root through app_process. Sends the request once each time the
# active Bluetooth device changes (optional periodic re-send: CODEC_RECHECK).

MODDIR=${XU_MODDIR:-${0%/*}}
. "$MODDIR/lib.sh"
load_conf

L() { log codec "$@"; }
DEX=$MODDIR/codec.dex

[ "$CODEC_ENABLE" = "1" ] || exit 0
if [ ! -f "$DEX" ]; then
  L "codec.dex missing in $MODDIR - codec forcing disabled (see src/build.sh)"
  exit 0
fi
chmod 444 "$DEX" 2>/dev/null

TO=""
command -v timeout >/dev/null 2>&1 && TO="timeout 40"

run_codec() {
  out=$(CLASSPATH="$DEX" $TO app_process /system/bin SetCodec 2>&1)
  rc=$?
  L "SetCodec rc=$rc"
  printf '%s\n' "$out" | tail -n 8 | while read -r line; do L "  $line"; done
  return $rc
}

try_apply() {
  i=0
  while [ "$i" -lt 3 ]; do
    run_codec && return 0
    i=$((i + 1))
    sleep 6
  done
  return 1
}

# lines describing the active Bluetooth device(s); changes when a device connects
# (grep -m 4 instead of grep | head: one process less per check)
bt_sig() {
  dumpsys bluetooth_manager 2>/dev/null | grep -i -m 4 'mActiveDevice'
}

# true if at least one active-device line is not "null" (builtins only, v1.6.1 started 4 processes here)
is_active() {
  _io=$IFS
  IFS='
'
  set -f
  for _il in $1; do
    case $_il in
      *[Nn][Uu][Ll][Ll]*|'') ;;
      *) set +f; IFS=$_io; return 0 ;;
    esac
  done
  set +f
  IFS=$_io
  return 1
}

single_instance codec
wait_boot
sleep "${XU_SLEEP:-30}"
L "=== boot: codec watcher started (poll ${CODEC_POLL}s, applies once per connection) ==="

# The request is sent ONCE each time the active Bluetooth device changes to a connected one.
# No periodic re-send (CODEC_RECHECK>0 adds one) and no blind timer (CODEC_FALLBACK>0 adds one).
last=""
since=0
empty=0
warned=0
while :; do
  if [ "$(getprop bluetooth.status)" = "off" ]; then
    last=""; since=0; empty=0
    sleep "$CODEC_POLL"
    continue
  fi

  sig=$(bt_sig)
  if [ -z "$sig" ]; then
    # this ROM's dump has no active-device lines, so a connection cannot be seen from here
    empty=$((empty + 1))
    if [ "$empty" -ge 3 ]; then
      if [ "$CODEC_FALLBACK" -gt 0 ]; then
        if [ "$since" -ge "$CODEC_FALLBACK" ]; then
          run_codec
          since=0
        fi
      elif [ "$warned" = 0 ]; then
        warned=1
        L "no active-device info in dumpsys and CODEC_FALLBACK=0: nothing is sent automatically (press the Action button after connecting)"
      fi
    fi
  else
    empty=0
    if [ "$sig" != "$last" ]; then
      last=$sig
      since=0
      if is_active "$sig"; then
        sleep 4
        try_apply
      fi
    elif [ "$CODEC_RECHECK" -gt 0 ] && is_active "$sig" && [ "$since" -ge "$CODEC_RECHECK" ]; then
      run_codec
      since=0
    fi
  fi

  sleep "$CODEC_POLL"
  since=$((since + CODEC_POLL))
done
