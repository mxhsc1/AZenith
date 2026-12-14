#!/system/bin/sh
# Runs when the module is removed. zram goes back to the ROM's own setup on reboot.
DATA=/data/adb/hyperenhanced
swapoff "$DATA/swapfile" >/dev/null 2>&1
start mi_thermald >/dev/null 2>&1
start thermald >/dev/null 2>&1
rm -rf "$DATA"
