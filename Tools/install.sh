#!/bin/zsh
# Installs one package on the main Mac, on the companion or on both. Run it on the main Mac.
#   zsh Tools/install.sh main      PACKAGE.zip
#   zsh Tools/install.sh companion PACKAGE.zip USER@ADDRESS
#   zsh Tools/install.sh both      PACKAGE.zip USER@ADDRESS
# The companion needs Remote Login turned on and this Mac's SSH key authorized.
# DESKLINK_ROUTE=ADDRESS reaches the same companion through another network. The key
# expected is still the one of USER@ADDRESS, so another computer is refused.
# DESKLINK_NEW_SIGNATURE=1 accepts a package with another certificate. macOS then asks for
# the permissions again, on both Macs.
# No password is requested or stored here.
set -euo pipefail
here="${0:A:h}"
where="${1:?main, companion or both}"; package="${2:?the .zip package}"; companion="${3:-}"
# Never install for real because of an option this script does not know.
if [[ "$where" == main ]]; then most=2; else most=3; fi
(( $# <= most )) && [[ "$companion" != -* ]] || { print -u2 "ERROR: unknown argument: ${argv[-1]}. Nothing was changed."; exit 1; }
[[ -f "$package" ]] || { print -u2 "ERROR: package not found: $package"; exit 1; }
ssh_options=(-o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=5)
if [[ -n "${DESKLINK_ROUTE:-}" ]]; then # "%" names the interface in fe80:: addresses and is special to ssh.
  ssh_options+=(-o "HostName=${DESKLINK_ROUTE//\%/%%}" -o "HostKeyAlias=${companion#*@}")
fi
remote() { ssh $ssh_options "$companion" "$@"; }

if [[ "$where" != main ]]; then
  [[ "$where" == (companion|both) ]] || { print -u2 "ERROR: use main, companion or both."; exit 1; }
  : "${companion:?the companion as user@address}"
  remote true || { print -u2 "ERROR: the companion did not accept the connection. Nothing was changed."; exit 1; }
  folder="$(remote 'mktemp -d /tmp/desklink-remote.XXXXXX')"
  [[ "$folder" == /tmp/desklink-remote.* ]] || { print -u2 "ERROR: unexpected answer from the companion."; exit 1; }
  trap 'remote "rm -rf $folder" || true' EXIT
  scp -q $ssh_options "$package" "$companion:$folder/package.zip"
  scp -q $ssh_options "$here/install-local.sh" "$companion:$folder/install-local.sh"
fi
on_companion() { print "— Companion —"; remote "DESKLINK_NEW_SIGNATURE='${DESKLINK_NEW_SIGNATURE:+1}' zsh $folder/install-local.sh $*"; }
on_main() { print "— Main Mac —"; zsh "$here/install-local.sh" "$@"; }

case "$where" in
  main) on_main "$package" ;;
  companion) on_companion $folder/package.zip ;;
  both)
    # Checks both before changing either. The companion opens last, when the main Mac is
    # already available, and resumes the saved connection by itself.
    on_main "$package" --check-only
    on_companion $folder/package.zip --check-only
    on_companion $folder/package.zip --install-only
    on_main "$package"
    on_companion --open-only ;;
esac
