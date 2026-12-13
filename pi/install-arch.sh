#!/usr/bin/env bash
set -euo pipefail

# Install the Seedsow Bluetooth controller bridge on an Arch-based desktop.
# Run from this checkout with: sudo bash pi/install-arch.sh
# Optional overrides:
#   SEEDSOW_ADAPTER=hci1
#   SEEDSOW_BIND=127.0.0.1
#   SEEDSOW_PORT=39391
#   SEEDSOW_CONNECTION_OUTPUT=/path/to/seedsow-connection-local.json

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    echo 'Run: sudo bash pi/install-arch.sh' >&2
    exit 1
fi

src=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
for name in pi/pi_bridge.py pi/pairing_agent.py pi/patch_nxbt.py \
            pi/bluez_compat.py pi/seedsow-input.service \
            pc/controller_protocol.py; do
    [[ -f "$src/$name" ]] || { echo "Missing installer file: $name" >&2; exit 1; }
done

if [[ -n ${SUDO_USER:-} && ${SUDO_USER} != root ]]; then
    owner=$SUDO_USER
    owner_home=$(getent passwd "$owner" | cut -d: -f6)
else
    owner=root
    owner_home=${HOME:-/root}
fi
[[ -n ${owner_home:-} ]] || { echo "Could not determine the user's home directory." >&2; exit 1; }
owner_group=$(id -gn "$owner")

adapter=${SEEDSOW_ADAPTER:-}
if [[ -z "$adapter" ]]; then
    for bluetooth_path in /sys/class/bluetooth/hci*; do
        if [[ -e "$bluetooth_path" ]]; then
            adapter=${bluetooth_path##*/}
            break
        fi
    done
fi
[[ -n "$adapter" ]] || {
    echo 'No Bluetooth adapter found. Set SEEDSOW_ADAPTER=hci0 (or similar) and retry.' >&2
    exit 1
}
if [[ "$adapter" == /org/bluez/* ]]; then
    adapter_path=$adapter
else
    adapter_path="/org/bluez/$adapter"
fi

bind=${SEEDSOW_BIND:-127.0.0.1}
port=${SEEDSOW_PORT:-39391}
connection_output=${SEEDSOW_CONNECTION_OUTPUT:-$owner_home/seedsow-connection-local.json}

[[ "$port" =~ ^[0-9]+$ && "$port" -ge 1 && "$port" -le 65535 ]] || {
    echo "Invalid SEEDSOW_PORT: $port" >&2
    exit 1
}
if [[ -e /opt/seedsow-input || -e /etc/seedsow-input.json ]]; then
    echo 'An existing Seedsow bridge installation was found; refusing to overwrite it.' >&2
    echo 'Stop and remove the old installation deliberately, then rerun this script.' >&2
    exit 1
fi

pacman -S --needed --noconfirm \
    bluez bluez-utils bluez-deprecated-tools dbus git \
    python python-dbus python-gobject rfkill tk

pin=ec4b800ad6c55de96bb6c7f9f84b5bdc59a4c975
stage=$(mktemp -d /tmp/seedsow-install-arch.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT HUP INT TERM

git init -q "$stage/nxbt"
git -C "$stage/nxbt" remote add origin https://github.com/Brikwerk/nxbt.git
git -C "$stage/nxbt" fetch -q --depth 1 origin "$pin"
git -C "$stage/nxbt" checkout -q --detach FETCH_HEAD
[[ "$(git -C "$stage/nxbt" rev-parse HEAD)" == "$pin" ]] || {
    echo 'Pinned NXBT revision check failed.' >&2
    exit 1
}
python3 "$src/pi/patch_nxbt.py" "$stage/nxbt/nxbt"
PYTHONPYCACHEPREFIX="$stage/pycache" python3 -m compileall -q \
    "$stage/nxbt/nxbt" "$src/pi" "$src/pc/controller_protocol.py"

install -d -m 755 /opt/seedsow-input/pi /opt/seedsow-input/pc /opt/seedsow-input/vendor
for name in pi_bridge.py pairing_agent.py; do
    install -m 644 "$src/pi/$name" "/opt/seedsow-input/pi/$name"
done
install -m 644 "$src/pc/controller_protocol.py" /opt/seedsow-input/pc/controller_protocol.py
cp -a "$stage/nxbt/nxbt" /opt/seedsow-input/vendor/
install -m 644 "$stage/nxbt/LICENSE" /opt/seedsow-input/vendor/NXBT-LICENSE.txt

if [[ -e /etc/seedsow-input.json ]]; then
    echo 'The bridge configuration appeared during installation; refusing to continue.' >&2
    exit 1
fi
SEEDSOW_SELECTED_ADAPTER="$adapter_path" \
SEEDSOW_SELECTED_BIND="$bind" \
SEEDSOW_SELECTED_PORT="$port" \
python3 - <<'PY'
import json, os, secrets, tempfile
from pathlib import Path

path = Path('/etc/seedsow-input.json')
config = {
    'token': secrets.token_hex(32),
    'port': int(os.environ['SEEDSOW_SELECTED_PORT']),
    'bind': os.environ['SEEDSOW_SELECTED_BIND'],
    'adapter': os.environ['SEEDSOW_SELECTED_ADAPTER'],
    'nxbt_path': '/opt/seedsow-input/vendor',
    'bridge_version': 'arch-local-1',
}
with tempfile.NamedTemporaryFile('w', encoding='utf-8', dir='/etc',
                                 prefix='.seedsow-input-', delete=False) as out:
    temporary = Path(out.name)
    os.chmod(temporary, 0o600)
    json.dump(config, out, indent=2)
    out.write('\n')
    out.flush()
    os.fsync(out.fileno())
temporary.replace(path)
os.chmod(path, 0o600)
PY

install -m 644 "$src/pi/seedsow-input.service" /etc/systemd/system/seedsow-input.service
systemctl daemon-reload
systemctl enable --now seedsow-input.service

CONNECTION_OUTPUT="$connection_output" CONNECTION_OWNER="$owner" \
CONNECTION_GROUP="$owner_group" python3 - <<'PY'
import grp, json, os, pwd
from pathlib import Path

output = Path(os.environ['CONNECTION_OUTPUT']).expanduser()
config = json.loads(Path('/etc/seedsow-input.json').read_text(encoding='utf-8'))
output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(json.dumps({
    'host': '127.0.0.1',
    'port': config['port'],
    'token': config['token'],
}, indent=2) + '\n', encoding='utf-8')
os.chmod(output, 0o600)
os.chown(output, pwd.getpwnam(os.environ['CONNECTION_OWNER']).pw_uid,
         grp.getgrnam(os.environ['CONNECTION_GROUP']).gr_gid)
print(f'Private connection file: {output}')
PY

systemctl --no-pager --full --lines=20 status seedsow-input.service
echo "Local Seedsow bridge is installed on $bind:$port using $adapter."
