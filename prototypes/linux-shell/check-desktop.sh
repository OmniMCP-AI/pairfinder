#!/bin/sh
# Run the installed desktop handoff against a disposable X11 session.
set -eu

shell_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
core_dir=$(CDPATH='' cd -- "${1:-target/debug}" && pwd)
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"; test ! -e "$fixture"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export HOME="$fixture/home"
export XDG_CONFIG_HOME="$fixture/config" XDG_DATA_HOME="$fixture/data"
export XDG_CACHE_HOME="$fixture/cache" XDG_STATE_HOME="$fixture/state"
export XDG_RUNTIME_DIR="$fixture/run"
export TMPDIR="$fixture/tmp"
export GDK_BACKEND=x11 GTK_A11Y=atspi GSETTINGS_BACKEND=memory
unset NO_AT_BRIDGE AT_SPI_BUS_ADDRESS
mkdir -m 700 "$HOME" "$XDG_RUNTIME_DIR" "$TMPDIR"

dbus-run-session -- xvfb-run -a /usr/bin/python3 -I \
    "$shell_dir/check-desktop.py" "$core_dir" "$fixture"
