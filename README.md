# Session Restore

A Bash utility for saving and restoring open application windows on Linux running X11.

## Features

- Save currently open application windows.
- Restore applications after logging back in.
- Remember which monitor each window was on.
- Restore workspace assignments.
- Preserve window positions and dimensions.
- Support EWMH-compatible window managers and i3.
- Restore Chrome windows and sessions.

## Requirements

- Bash
- wmctrl
- xprop
- xwininfo
- xrandr
- jq (for i3 support)

### Arch Linux

sudo pacman -S wmctrl xorg-xprop xorg-xwininfo xorg-xrandr jq

## Usage

./session.sh snapshot

./session.sh save

./session.sh restore

./session.sh show

## Configuration

Custom application launch commands can be configured through the LAUNCH associative array.

Session data is stored in ~/.local/state/session-restore/.

## License

MIT
