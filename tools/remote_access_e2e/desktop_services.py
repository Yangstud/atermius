#!/usr/bin/env python3
"""Stand-ins for the desktop services the Linux tray talks to, for
linux_packaged_check.py.

  desktop_services.py <log>

Owns org.kde.StatusNotifierWatcher (with a registered host) and
org.freedesktop.Notifications on the session bus and appends one line per
event to <log>:

  ready
  register service=<name> sender=<unique name>
  vanished service=<name>
  notify summary=<text>
"""
import sys

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib  # noqa: E402

WATCHER_XML = """<node><interface name="org.kde.StatusNotifierWatcher">
  <method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
  <method name="RegisterStatusNotifierHost"><arg type="s" direction="in"/></method>
  <property name="RegisteredStatusNotifierItems" type="as" access="read"/>
  <property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
  <property name="ProtocolVersion" type="i" access="read"/>
  <signal name="StatusNotifierItemRegistered"><arg type="s"/></signal>
  <signal name="StatusNotifierItemUnregistered"><arg type="s"/></signal>
  <signal name="StatusNotifierHostRegistered"/>
  <signal name="StatusNotifierHostUnregistered"/>
</interface></node>"""

NOTIFY_XML = """<node><interface name="org.freedesktop.Notifications">
  <method name="Notify">
    <arg type="s" direction="in"/><arg type="u" direction="in"/>
    <arg type="s" direction="in"/><arg type="s" direction="in"/>
    <arg type="s" direction="in"/><arg type="as" direction="in"/>
    <arg type="a{sv}" direction="in"/><arg type="i" direction="in"/>
    <arg type="u" direction="out"/>
  </method>
  <method name="GetCapabilities"><arg type="as" direction="out"/></method>
  <method name="GetServerInformation">
    <arg type="s" direction="out"/><arg type="s" direction="out"/>
    <arg type="s" direction="out"/><arg type="s" direction="out"/>
  </method>
  <method name="CloseNotification"><arg type="u" direction="in"/></method>
</interface></node>"""


def main() -> None:
    log_file = open(sys.argv[1], "a", buffering=1)

    def log(line: str) -> None:
        log_file.write(line + "\n")

    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    items: list[str] = []

    def watcher_call(conn, sender, path, iface, method, params, invocation):
        if method == "RegisterStatusNotifierItem":
            service = params.unpack()[0]
            items.append(service)
            log(f"register service={service} sender={sender}")
            watched = sender if service.startswith("/") else service

            def vanished(_conn, _name, service=service):
                if service in items:
                    items.remove(service)
                    log(f"vanished service={service}")

            Gio.bus_watch_name_on_connection(
                conn, watched, Gio.BusNameWatcherFlags.NONE, None, vanished
            )
            conn.emit_signal(
                None,
                "/StatusNotifierWatcher",
                "org.kde.StatusNotifierWatcher",
                "StatusNotifierItemRegistered",
                GLib.Variant("(s)", (service,)),
            )
        invocation.return_value(None)

    def watcher_get(conn, sender, path, iface, prop):
        if prop == "RegisteredStatusNotifierItems":
            return GLib.Variant("as", items)
        if prop == "IsStatusNotifierHostRegistered":
            return GLib.Variant("b", True)
        if prop == "ProtocolVersion":
            return GLib.Variant("i", 0)
        return None

    def notify_call(conn, sender, path, iface, method, params, invocation):
        if method == "Notify":
            summary = params.unpack()[3]
            log(f"notify summary={summary!r}")
            invocation.return_value(GLib.Variant("(u)", (1,)))
        elif method == "GetCapabilities":
            invocation.return_value(GLib.Variant("(as)", (["body"],)))
        elif method == "GetServerInformation":
            invocation.return_value(GLib.Variant("(ssss)", ("mock", "e2e", "1", "1.2")))
        else:
            invocation.return_value(None)

    watcher = Gio.DBusNodeInfo.new_for_xml(WATCHER_XML).interfaces[0]
    bus.register_object("/StatusNotifierWatcher", watcher, watcher_call, watcher_get, None)
    notifications = Gio.DBusNodeInfo.new_for_xml(NOTIFY_XML).interfaces[0]
    bus.register_object("/org/freedesktop/Notifications", notifications, notify_call, None, None)
    owned = {"count": 0}

    def acquired(*_):
        owned["count"] += 1
        if owned["count"] == 2:
            log("ready")

    loop = GLib.MainLoop()
    for name in ("org.kde.StatusNotifierWatcher", "org.freedesktop.Notifications"):
        Gio.bus_own_name_on_connection(
            bus, name, Gio.BusNameOwnerFlags.NONE, acquired, lambda *_: loop.quit()
        )
    loop.run()


if __name__ == "__main__":
    main()
