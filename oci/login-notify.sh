#!/bin/sh
# Sends a phone notification when a session opens or closes on this host.
# Called by pam_exec from /etc/pam.d/sshd and /etc/pam.d/login:
#
#   session optional pam_exec.so quiet /usr/local/sbin/hm-login-notify
#
# "optional" and the unconditional exit 0 are the point: a notifier that can
# refuse a login is a lockout waiting to happen. The send is detached, so a
# slow or dead ntfy never delays a login either.
#
# Config: /etc/hm-oci/login-notify.env (NTFY_URL, NTFY_TOKEN, IGNORE_USERS).
# Not covered: `tailscale ssh` sessions, which do not go through PAM.

CONF=${HM_LOGIN_CONF:-/etc/hm-oci/login-notify.env}
STATE=${HM_LOGIN_STATE:-/run/hm-login}

[ -r "$CONF" ] || exit 0
. "$CONF"
[ -n "$NTFY_URL" ] || exit 0

case "$PAM_TYPE" in
  open_session|close_session) ;;
  *) exit 0 ;;
esac

user=${PAM_USER:-?}
for u in $(echo "${IGNORE_USERS:-}" | tr ',' ' '); do
  [ "$u" = "$user" ] && exit 0
done

host=$(hostname -s 2>/dev/null || hostname)
now=$(date +%s)
when=$(date '+%Y-%m-%d %H:%M %Z')
from=${PAM_RHOST:-}
case "$from" in
  "")                    where="on the console${PAM_TTY:+ ($PAM_TTY)}" ;;
  127.0.0.1|::1|localhost) where="from localhost (Cloudflare tunnel or a local hop)" ;;
  *)                     where="from $from" ;;
esac
via=${PAM_SERVICE:-?}

# sshd runs open_session and close_session in the same per-connection
# process, so its pid pairs the two and gives the session length.
key="$STATE/$PPID"

if [ "$PAM_TYPE" = open_session ]; then
  mkdir -p "$STATE" 2>/dev/null && chmod 700 "$STATE" 2>/dev/null
  echo "$now" > "$key" 2>/dev/null
  title="Login: $user on $host"
  body="$user logged in $where via $via at $when"
  prio=4; tags=key
else
  dur=""
  if [ -r "$key" ]; then
    start=$(cat "$key" 2>/dev/null); rm -f "$key"
    case "$start" in
      ''|*[!0-9]*) ;;
      *) s=$((now - start))
         if [ $s -ge 3600 ]; then dur=" after $((s / 3600))h $((s % 3600 / 60))m"
         elif [ $s -ge 60 ]; then dur=" after $((s / 60))m"
         else dur=" after ${s}s"; fi ;;
    esac
  fi
  title="Logout: $user on $host"
  body="$user's session $where ended$dur at $when"
  prio=3; tags=door
fi

set -- -s -m 10 -o /dev/null -H "Title: $title" -H "Priority: $prio" -H "Tags: $tags"
[ -n "$NTFY_TOKEN" ] && set -- "$@" -H "Authorization: Bearer $NTFY_TOKEN"

# Detached: pam_exec waits for this script, not for the curl it leaves behind.
setsid curl "$@" --data-binary "$body" "$NTFY_URL" </dev/null >/dev/null 2>&1 &

exit 0
