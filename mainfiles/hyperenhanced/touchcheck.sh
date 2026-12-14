#!/system/bin/sh
# On-device check for the touch tuning. Run as root:
#   su -c 'sh /data/adb/modules/AZenith/hyperenhanced/touchcheck.sh'            read-only report
#   su -c 'sh .../touchcheck.sh test <id> <value>'
#        one round trip on ONE id: read -> write <value> -> read -> write the old value back -> read.
#        Use it to see whether an id is accepted, whether it reads back, and whether a get/set code is right.
#   su -c 'sh .../touchcheck.sh reset <id>'    sends the Game Turbo reset (TOUCHFEAT_RESET_CODE) for ONE id
# Nothing here writes anything unless you use "test" or "reset".
MODDIR=${XU_MODDIR:-${0%/*}}
. "$MODDIR/lib.sh"
load_conf

rd() { if hal_get "$1"; then echo "$HV"; else echo "(unreadable)"; fi; }

echo "== HAL =="
service check "$HAL" 2>&1 | head -n 1
echo "get code $TOUCH_GET_CODE, set code $TOUCH_SET_CODE, display $TOUCH_DISPLAY"
echo
echo "== raw reply for mode 0 (what hal_get parses) =="
service call "$HAL" "$TOUCH_GET_CODE" i32 "$TOUCH_DISPLAY" i32 0 2>&1 | head -n 6
echo
echo "== values now (modes 0-16) =="
_i=0
while [ "$_i" -le 16 ]; do
  printf '  id %-3s %s\n' "$_i" "$(rd "$_i")"
  _i=$((_i + 1))
done
echo
echo "== touch IC =="
echo "node: $TOUCH480_NODE"
echo "reads: $(cat "$TOUCH480_NODE" 2>/dev/null || echo 'node not found')"
echo
echo "== Game Turbo switch (written while a game is open, reset afterwards) =="
echo "id: ${TOUCHFEAT_ID:-(none)}   reset code: ${TOUCHFEAT_RESET_CODE:-(none)}   (it can not be read back)"
echo
echo "== touch IC node =="
echo "the node is an on/off switch: write 0 -> 240HZ, any other value -> 480HZ"

case $1 in
  reset)
    _id=$(num "$2" "")
    if [ -z "$_id" ] || [ -z "$TOUCHFEAT_RESET_CODE" ]; then echo "usage: touchcheck.sh reset <id>  (needs TOUCHFEAT_RESET_CODE in config.conf)"; exit 1; fi
    echo
    echo "== reset id $_id with code $TOUCHFEAT_RESET_CODE =="
    echo "before : $(rd "$_id")"
    hal_reset "$_id"
    echo "after  : $(rd "$_id")   (-1/unreadable = unset)"
    echo "HAL log: logcat -d | grep TouchFeatureImpl   should show: modeReset id:$TOUCH_DISPLAY, mode:$_id"
    ;;
  test)
    _id=$(num "$2" ""); _v=$(num "$3" "")
    if [ -z "$_id" ] || [ -z "$_v" ]; then echo "usage: touchcheck.sh test <id> <value>"; exit 1; fi
    echo
    echo "== round trip on id $_id =="
    _old=$(rd "$_id");           echo "before : $_old"
    hal_set "$_id" "$_v";        echo "wrote  : $_v"
    echo "after  : $(rd "$_id")"
    case $_old in
      '(unreadable)') echo "the old value could not be read, so it is NOT written back (set it yourself if needed)" ;;
      *) hal_set "$_id" "$_old"; echo "wrote back $_old"; echo "final  : $(rd "$_id")" ;;
    esac
    ;;
esac
