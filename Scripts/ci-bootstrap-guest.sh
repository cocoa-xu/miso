#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH LC_ALL=C
umask 077

case "$1" in
  identity)
    sw_vers -productVersion
    sw_vers -buildVersion
    sysctl -n hw.model kern.hv_vmm_present kern.bootsessionuuid
    for volume in / /System/Volumes/Data; do
      diskutil info -plist "$volume" | plutil -extract APFSVolumeGroupID raw -
    done
    exit 0
    ;;
  allocate)
    test ! -e /opt/homebrew && test ! -L /opt/homebrew || { echo "Guest Homebrew prefix exists" >&2; exit 1; }
    exec mktemp -d /private/var/tmp/miso-bootstrap.XXXXXXXX
    ;;
esac

op=$1
dir=$2
case "$dir" in /private/var/tmp/miso-bootstrap.????????) ;; *) exit 64 ;; esac
test ! -L "$dir" && test "$(stat -f '%Su:%Lp' "$dir")" = root:700
cd "$dir"
case "$op" in
  state)
    if test -s install/journal.json; then echo journal
    elif test -d install; then echo incomplete
    elif test -d staged; then echo staged
    else echo empty
    fi
    ;;
  tool)
    cat > miso.partial
    test "$(shasum -a 256 miso.partial | awk '{print $1}')" = "$3"
    chmod 0700 miso.partial
    codesign --verify --strict miso.partial
    mv -f miso.partial miso
    ;;
  stage)
    incoming=$(mktemp -d "$dir/staging.XXXXXXXX")
    trap 'rm -rf "$incoming"' EXIT
    tar --no-same-owner -xpf - -C "$incoming"
    test "$(shasum -a 256 "$incoming/journal.json" | awk '{print $1}')" = "$3"
    test ! -e staged
    mv "$incoming" staged
    ;;
  install)
    test -d staged && test ! -e install
    test "$(shasum -a 256 miso | awk '{print $1}')" = "$3"
    cd /
    exec "$dir/miso" base bootstrap install-guest --staged "$dir/staged" --staging-journal-sha256 "$4" --output "$dir/install"
    ;;
  evidence)
    exec tar -czf - -C install journal.json logs
    ;;
  clean)
    test -f install/journal.json && test "$(shasum -a 256 install/journal.json | awk '{print $1}')" = "$3"
    rm -rf staged
    rm -f miso
    ;;
  *) exit 64 ;;
esac
