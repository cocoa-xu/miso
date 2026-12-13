#!/bin/bash
set -euo pipefail
umask 077

if [[ $# != 3 ]]; then
  echo 'Usage: ci-bootstrap-fixture.sh MISO FIXTURE OUTPUT | prepare STATIC_VM FIXTURE' >&2
  exit 64
fi
scripts=$(cd "$(dirname "$0")" && pwd -P)
tart=$(command -v tart)
mode=test
if [[ $1 == prepare ]]; then
  mode=prepare
  source_vm=$(cd "$2" && pwd -P)
  fixture=$(cd "$3" && pwd -P)
  output="$fixture"
  password_file=${MISO_FIXTURE_GUEST_PASSWORD_FILE:?Set the owner-only guest credential file for first enrollment}
  [[ -f "$password_file" && ! -L "$password_file" && $(stat -f %u "$password_file") == "$(id -u)" ]]
  [[ $(stat -f %Lp "$password_file") =~ ^[46]00$ ]]
  [[ ! -e "$fixture/guest" && ! -L "$fixture/guest" ]] || { echo "Fixture guest already exists" >&2; exit 1; }
else
  miso=$1
  fixture=$(cd "$2" && pwd -P)
  mkdir -p "$3"
  output=$(cd "$3" && pwd -P)
  source_vm=$(cd "$fixture/guest/01-static" && pwd -P)
  [[ -s "$fixture/guest/ssh_config" ]]
fi
[[ -s "$fixture/recipe.json" && -d "$fixture/inputs" ]]
for name in config.json nvram.bin disk.img; do [[ -f "$source_vm/$name" && ! -L "$source_vm/$name" ]]; done
case "$output/" in "$source_vm/"*) echo 'Output overlaps the source VM' >&2; exit 1;; esac
case "$fixture" in *[\"\\\*\?\[%]*|*$'\n'*|*$'\r'*) echo 'Unsupported character in fixture path' >&2; exit 1;; esac

work=$(mktemp -d "$output/fixture.XXXXXXXX")
export TART_HOME="$work/tart" TART_NO_AUTO_PRUNE=1
name=bootstrap-test
clone="$TART_HOME/vms/$name"
mkdir -p "$clone"
snapshot() { stat -f '%i %z %b %.9Fm %.9Fc' "$source_vm"/{config.json,nvram.bin,disk.img}; }
snapshot > "$work/source.before"
pid=
claimed=false
completed=false
stop_vm() {
  [[ -n "$pid" ]] || return 0
  if kill -0 "$pid" 2>/dev/null; then "$tart" stop "$name" --timeout 45 >> "$work/stop.log" 2>&1 || return 1; fi
  for ((n=0;n<30;n++)); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  if kill -0 "$pid" 2>/dev/null; then echo "Test VM $pid still running; retaining $clone" >&2; return 1; fi
  wait "$pid" || true
  pid=
}
finish() {
  rc=$?
  if [[ "$completed" != true && "$rc" == 0 ]]; then rc=1; fi
  trap - EXIT INT TERM
  if ! stop_vm; then echo 1 > "$work/exit"; exit 1; fi
  snapshot > "$work/source.after" && cmp "$work/source.before" "$work/source.after" || rc=1
  rm -rf "$clone"
  if [[ "$mode" == prepare ]]; then
    rm -rf "$work/guest"
    rm -f "$work/identity" "$work/identity.pub" "$work/askpass" "$work/public-key-probe.img"
  fi
  if [[ "$claimed" == true ]]; then rmdir "$output/.bootstrap-fixture.lock" || rc=1; fi
  printf '%s\n' "$rc" > "$work/exit"
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT TERM
mkdir "$output/.bootstrap-fixture.lock" || { echo 'Another fixture operation owns this output' >&2; exit 1; }
claimed=true
if /usr/sbin/lsof -t "$source_vm"/{config.json,nvram.bin,disk.img} > "$work/source-open-pids"; then
  echo 'A process is using the source VM' >&2
  exit 1
fi
for file in config.json nvram.bin disk.img; do
  /bin/cp -c "$source_vm/$file" "$clone/$file"
  [[ ! "$source_vm/$file" -ef "$clone/$file" ]]
done
"$tart" set "$name" --random-mac
mac=$(/usr/bin/plutil -extract macAddress raw "$clone/config.json")
[[ "$mac" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]]
start_vm() {
  "$tart" run "$name" --no-graphics --no-audio --no-clipboard >> "$work/boot.log" 2>&1 &
  pid=$!
  ip=
  for ((n=0;n<90;n++)); do
    if ! kill -0 "$pid" 2>/dev/null; then cat "$work/boot.log" >&2; return 1; fi
    ip=$("$tart" ip "$name" 2>/dev/null || true)
    [[ -z "$ip" ]] || break
    sleep 2
  done
  /usr/bin/python3 -c 'import ipaddress,sys; address=ipaddress.ip_address(sys.argv[1]); sys.exit(not address.is_private or address.is_loopback)' "$ip"
}
if [[ "$mode" == prepare ]]; then
  /usr/bin/python3 "$scripts/ci-bootstrap-pin.py" --expect-empty "$clone/disk.img"
  start_vm
  for ((n=0;n<60;n++)); do
    kill -0 "$pid"
    /usr/bin/ssh-keyscan -T 3 -t ed25519 "$ip" > "$work/handshake" 2>/dev/null || true
    /usr/bin/awk '$2=="ssh-ed25519"{print $2,$3}' "$work/handshake" > "$work/handshake-public"
    [[ -s "$work/handshake-public" ]] && break
    sleep 2
  done
  [[ -s "$work/handshake-public" ]] || { echo 'Guest SSH key exchange did not become ready' >&2; exit 1; }
  for ((n=1;n<=12;n++)); do
    kill -0 "$pid"
    probe="$work/public-key-probe.img"
    /bin/cp -c "$clone/disk.img" "$probe"
    [[ ! "$probe" -ef "$clone/disk.img" ]]
    rc=0
    /usr/bin/python3 "$scripts/ci-bootstrap-pin.py" "$probe" > "$work/known_hosts" || rc=$?
    rm "$probe"
    case "$rc" in
      0) break ;;
      75) sleep 2 ;;
      *) exit "$rc" ;;
    esac
  done
  [[ -s "$work/known_hosts" ]] || { echo 'Guest public host key was not persisted' >&2; exit 1; }
  /usr/bin/awk '{print $2,$3}' "$work/known_hosts" | cmp - "$work/handshake-public"
  /usr/bin/ssh-keygen -lf "$work/known_hosts" > "$work/pinned-key.txt"
  /usr/bin/ssh-keygen -q -t ed25519 -N '' -C miso-bootstrap-fixture -f "$work/identity"
  cat > "$work/managed_config" <<EOF
Host miso-bootstrap-fixture
  User admin
  UserKnownHostsFile "$work/known_hosts"
  GlobalKnownHostsFile /dev/null
  IdentityFile "$work/identity"
  IdentitiesOnly yes
EOF
  managed="$work/managed_config"
else
  managed="$fixture/guest/ssh_config"
  start_vm
fi
alias=miso-bootstrap-fixture
cat > "$work/ssh_config" <<EOF
Host miso-bootstrap-fixture
  HostName $ip
  HostKeyAlias miso-bootstrap-fixture
  Include "$managed"
EOF
ssh=(/usr/bin/ssh -T -F "$work/ssh_config" -o StrictHostKeyChecking=yes -o UpdateHostKeys=no
     -o ForwardAgent=no -o ClearAllForwardings=yes -o ConnectTimeout=4)
shutdown_guest() {
  local rc=0
  "${ssh[@]}" -o BatchMode=yes -- "$alias" '/bin/sync && /usr/bin/sudo -n /sbin/shutdown -h now' </dev/null >>"$work/stop.log" 2>&1 || rc=$?
  [[ "$rc" == 0 || "$rc" == 255 ]] || return "$rc"
  for ((n=0;n<120;n++)); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  if kill -0 "$pid" 2>/dev/null; then echo 'Guest shutdown did not complete' >&2; return 1; fi
  wait "$pid"
  pid=
}
if [[ "$mode" == prepare ]]; then
  printf '%s\n' '#!/bin/sh' 'exec /bin/cat "$MISO_FIXTURE_GUEST_PASSWORD_FILE"' > "$work/askpass"
  chmod 0700 "$work/askpass"
  export SSH_ASKPASS="$work/askpass" SSH_ASKPASS_REQUIRE=force DISPLAY=miso MISO_FIXTURE_GUEST_PASSWORD_FILE="$password_file"
  bootstrap_auth=(-o PubkeyAuthentication=no -o PreferredAuthentications=password -o NumberOfPasswordPrompts=1)
else
  bootstrap_auth=(-o BatchMode=yes)
fi
observed=
for ((n=0;n<60;n++)); do
  if ! kill -0 "$pid" 2>/dev/null; then cat "$work/boot.log" >&2; exit 1; fi
  if observed=$("${ssh[@]}" "${bootstrap_auth[@]}" -- "$alias" "/sbin/ifconfig en0 | /usr/bin/awk '/ether /{print \$2;exit}'" </dev/null 2>"$work/ssh.log"); then break; fi
  sleep 2
done
[[ "$observed" == "$mac" ]] || { cat "$work/ssh.log" >&2; echo 'Guest NIC does not match the clone' >&2; exit 1; }
if [[ "$mode" == prepare ]]; then
  observed=$("${ssh[@]}" "${bootstrap_auth[@]}" -- "$alias" 'sw_vers -productVersion; sw_vers -buildVersion' </dev/null)
  expected=$(/usr/bin/python3 -c 'import json,sys; t=json.load(open(sys.argv[1]))["target"]; print(t["version"],t["build"],sep="\n")' "$fixture/recipe.json")
  [[ "$observed" == "$expected" ]]
  "${ssh[@]}" "${bootstrap_auth[@]}" -- "$alias" 'set -eu; umask 077; test "$(id -un)" = admin; test ! -e /opt/homebrew; test ! -L "$HOME/.ssh"; mkdir -p "$HOME/.ssh"; test ! -e "$HOME/.ssh/authorized_keys"; test ! -L "$HOME/.ssh/authorized_keys"; cat > "$HOME/.ssh/authorized_keys"' < "$work/identity.pub"
  unset SSH_ASKPASS SSH_ASKPASS_REQUIRE DISPLAY MISO_FIXTURE_GUEST_PASSWORD_FILE
  "${ssh[@]}" -o BatchMode=yes -- "$alias" '/usr/bin/sudo -n -k /usr/bin/id -u' </dev/null | /usr/bin/grep -Fx 0
  shutdown_guest
  snapshot > "$work/source.after"
  cmp "$work/source.before" "$work/source.after"
  mkdir "$work/guest"
  mv "$work/identity" "$work/identity.pub" "$work/known_hosts" "$work/guest/"
  cat > "$work/guest/ssh_config" <<EOF
Host miso-bootstrap-fixture
  User admin
  UserKnownHostsFile "$fixture/guest/known_hosts"
  GlobalKnownHostsFile /dev/null
  IdentityFile "$fixture/guest/identity"
  IdentitiesOnly yes
EOF
  mv "$clone" "$work/guest/01-static"
  mv "$work/guest" "$fixture/guest"
  completed=true
  exit 0
fi
args=(--miso "$miso" --recipe "$fixture/recipe.json" --inputs "$fixture/inputs"
      --ssh-config "$work/ssh_config" --guest "$alias" --output "$output/bootstrap")
/usr/bin/python3 "$scripts/ci-bootstrap-guest.py" "${args[@]}" | tee "$work/first.txt"
/usr/bin/python3 "$scripts/ci-bootstrap-guest.py" "${args[@]}" | tee "$work/retry.txt"
cmp "$work/first.txt" "$work/retry.txt"
if [[ ${MISO_TEST_BOTTLES:-false} == true ]]; then
  /usr/bin/python3 "$scripts/ci-bottle-guest.py" "$miso" "$fixture" "$output/bottles" "$work/ssh_config"
fi
shutdown_guest
completed=true
