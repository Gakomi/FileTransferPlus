#!/bin/sh
# Opens the FileTransferPlus ports to private networks. Run with sudo.
# Usage: firewall.sh [add|remove]
set -eu

action=${1:-add}
case $action in
  add | remove) ;;
  *) echo "Usage: $0 [add|remove]" >&2; exit 2 ;;
esac
if [ "$(id -u)" -ne 0 ]; then
  echo "Run this with sudo." >&2
  exit 1
fi

networks="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
rules="45454:udp 45455:tcp" # discovery, transfers

if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
  for rule in $rules; do
    for network in $networks; do
      set -- allow from "$network" to any port "${rule%:*}" proto "${rule#*:}"
      if [ "$action" = add ]; then ufw "$@"; else ufw delete "$@"; fi
    done
  done
elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
  for rule in $rules; do
    for network in $networks; do
      firewall-cmd --permanent "--$action-rich-rule=rule family=ipv4 source address=$network port port=${rule%:*} protocol=${rule#*:} accept"
    done
  done
  firewall-cmd --reload
else
  echo "No active ufw or firewalld found; nothing changed."
fi
