#!/usr/bin/env bash
# host-os.sh — the one definition of host-OS detection for shell. SOURCED, not
# executed. It only defines `host_os` and `scratch_root` (no `set` options, no
# variables), so it is safe to source into hooks and interactive shells.
#
# host_os -> darwin | linux | other. Detect the OS, then run that OS's command;
# never launch one platform's form and sniff its error to try the other, and
# never probe for /proc. `other` branches keep whatever the caller did before
# detection so unknown platforms are no worse off.
#
# Consumers locate this file through their skill's `shared/os` link
# (skills/<skill>/shared/os -> ../../../shared/os) and keep an identical inline
# copy as the fallback for a materialized install shipped without shared/os:
#   shared/vendors/scripts/vendor-launch.sh   (vendors_host_os)
# The Python twin is hostos.py in this directory.

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  printf "host-os.sh is a library; source it.\n" >&2
  exit 2
fi

host_os() {
  case "$(uname -s 2>/dev/null)" in
    Darwin) printf 'darwin\n' ;;
    Linux)  printf 'linux\n' ;;
    *)      printf 'other\n' ;;
  esac
}

# scratch_root -> the directory for large scratch dirs (run dirs, work trees,
# vendor work/output dirs). Linux: /var/tmp, because /tmp is a RAM-backed tmpfs
# on some hosts and a big run can fill it (systemd-tmpfiles ages /var/tmp out
# after 30 days). macOS and other: /tmp, which is already on disk there and
# which macOS's daily tmp_cleaner prunes after 3 idle days, while /var/tmp is
# never cleaned. Small transient files keep following ${TMPDIR:-/tmp}.
scratch_root() {
  case "$(host_os)" in
    linux) printf '/var/tmp\n' ;;
    *)     printf '/tmp\n' ;;
  esac
}
