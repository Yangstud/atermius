# Embedded Local Shell

On Windows, Linux and macOS, open the workspace **+** menu and choose **Local
Console**, an installed shell, or **Local shell options…**. The options dialog
lets you choose a shell and its starting directory. The session runs inside an
Atermius terminal tab through a PTY.

Windows choices include cmd, Windows PowerShell, PowerShell 7 and Git Bash when
installed. POSIX choices include bash, zsh, fish, sh and PowerShell 7 when found.
The system-default entry uses the host's normal shell. Browser and mobile
clients display an explanation that a desktop app is required. Android has no
local shell; its serial Console (USB-to-serial adapters over OTG) is described
in [quick connect](QUICK-CONNECT.md).

Use the tab or pane controls to split horizontally or vertically, duplicate,
move between panes, close, or detach a desktop terminal window. Splitting a lone
Shell creates an independent PTY. Shell panes can share a layout with SSH,
Telnet, RDP, VNC and file panes. Input and resizing belong to the selected pane;
closing one Shell leaves the others running.

A duplicate is only added to the tab bar; the tab you are on (or Home) stays in
front. Right-clicking a tab selects it before its menu opens, so duplicating a
background tab from its own menu brings that tab forward, not the copy. Turn on
*Settings › Workspace › Tabs › Switch to a duplicated tab* to bring the copy to
the front instead (stored on this device only).

Duplicates preserve the selected shell and starting directory. Linux also reads
the current directory from the running shell when available; Windows and macOS
retain the configured starting directory. A serial Console keeps its port
(COM port, macOS `/dev/cu.*` device, Linux `/dev/ttyS*`, `/dev/ttyUSB*`,
`/dev/ttyACM*`, `/dev/ttyAMA*` or `/dev/serial/by-id/*` device, or Android
`usb:` adapter id) and baud rate when
duplicated or split. Opening the same serial port may fail if the operating
system or another tab already has it in use; it never falls back to a Shell.

Saved window sets retain the shell kind and directory in the existing encrypted
layout storage. Executable paths and command strings are not accepted from a
saved layout. Older clients cannot read the additional shell settings. MCP's
existing `console_open` tool continues to open the default local shell; live
Shell sessions support the existing terminal read/input tools.

Input is limited to 1 MiB per batch and pending queue. Oversized pastes are
rejected as a whole. Output uses the existing bounded terminal scrollback.
The PTY belongs to its tab and is closed when the tab or local workspace closes.

## Console on another device

With [remote access](REMOTE-ACCESS.md), a Shell or a serial port can also be
opened on another of your devices: **Remote devices › New console** or
**Serial port…**, or **Console on another device…** in the Add menu. The
session runs on the device that owns the shell or the port (a Windows, Linux
or macOS computer for a shell; any target with a serial port, including
Android with an adapter that already has USB permission there). Only ports in
that device's current list can be opened. The tab appears on that device in
the background with a remote badge, without switching what is shown there.
**End on <device>** closes it; if the connection drops it stays 30 minutes for
reattaching, and selecting it on that device turns it into an ordinary local
tab. A port already open there is reported as busy, with the option to attach
to the existing session. A local Shell or serial Console can in turn be viewed
or controlled from another device when Remote session sync is on; serial
output is passed byte for byte. Browsers can open neither unless the target
allowed them.
