#!/bin/bash -p
# The system installer may run at loginwindow (MDM). Complete the same
# operator setup on the first real console login, once per installation.
set -euo pipefail
umask 077
base="/Library/Application Support/DeskRemoteNetwork"
owner="$base/state/operator.uid"
socket="$base/socket/tailscaled.sock"
cli=/Library/PrivilegedHelperTools/local.deskremote.tailscale
for path in "$base" "$base/socket" "$base/state" "$cli" "$socket"; do
    [[ "$EUID" == 0 && ! -L "$path" && -O "$path" ]] || exit 1
done
[[ -S "$socket" && ! -L "$owner" && ! -L "$owner.new" && ! -L "$base/state/operator.ready" ]] || exit 1
if [[ -s "$owner" ]]; then
    read -r uid < "$owner"
else
    uid="$(/usr/bin/stat -f %u /dev/console)"
fi
[[ "$uid" =~ ^[1-9][0-9]*$ && "$uid" -ge 501 ]] || exit 1
user="$(/usr/bin/id -un "$uid")"
[[ "$user" != Guest && "$user" != _* && "$user" != loginwindow && "$user" != root ]] || exit 1
[[ "$(/usr/bin/id -u "$user")" == "$uid" ]] || exit 1
"$cli" --socket="$socket" set --operator="$user"
# The private socket is never made searchable by the whole users group.
if [[ ! -s "$owner" && "$(/usr/bin/stat -f %u /dev/console)" != "$uid" ]]; then exit 1; fi
/bin/chmod -N "$base/socket"
/bin/chmod +a "user:$user allow search" "$base/socket"
printf '%s\n' "$uid" > "$owner.new"
/bin/mv -f "$owner.new" "$owner"
printf '%s\n' "$uid" > "$base/state/operator.ready"
