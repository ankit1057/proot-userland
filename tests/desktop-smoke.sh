#!/bin/sh
# CI smoke test, run inside the built tree: start the desktop, check that a WebSocket client
# reaches the VNC server through websockify and that the window manager runs, then stop it.
set -u
RUN=/tmp/.desktop-smoke
mkdir -p "$RUN" && chmod 700 "$RUN"
TOK=$RUN/tokens
printf 'smoke: unix_socket:%s/vnc.sock\n' "$RUN" > "$TOK"
chmod 600 "$TOK"
export DESKTOP_TOKEN_FILE=$TOK DESKTOP_RUN_DIR=$RUN DESKTOP_PORT=16080 DESKTOP_DISPLAY=:7
/usr/local/bin/desktop-start > /tmp/desktop-smoke.log 2>&1 &
ok=0
i=0
while [ $i -lt 90 ]; do
  if pgrep -x xfwm4 >/dev/null 2>&1 && python3 /tmp/ws-rfb-check.py 16080 smoke 2>/dev/null; then
    ok=1
    break
  fi
  sleep 1
  i=$((i + 1))
done
[ $ok = 1 ] || python3 /tmp/ws-rfb-check.py 16080 smoke
echo "--- desktop processes"
ps -eo pid,rss,args | grep -E 'Xvnc|websockify|dbus-daemon|xfce|xfwm|xfdesktop|xfsettingsd|xfconfd' | grep -v grep
/usr/local/bin/desktop-stop
sleep 2
echo "--- desktop-start log"
tail -n 60 /tmp/desktop-smoke.log
if pgrep -x Xvnc >/dev/null 2>&1; then
  echo "Xvnc still running after desktop-stop" >&2
  ok=0
fi
if [ $ok = 1 ]; then echo "desktop smoke: OK"; else echo "desktop smoke: FAILED" >&2; exit 1; fi
