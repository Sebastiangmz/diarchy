"""window.py LOG TITLE [animate] [menu]: a GTK 4 window for the lab.

Every input event that reaches it becomes one JSON line in LOG, with `t` in microseconds since the epoch, and once a
second a line with the number of frames it drew and its size. Each key press turns the wide box white or dark, so a
test can time a key until its picture. `animate` draws all the time, `menu` opens a tall menu after 0.8 s.
"""
import json
import sys
import time

import gi

gi.require_version("Gdk", "4.0")
gi.require_version("Gtk", "4.0")
from gi.repository import Gdk, GLib, Gtk  # noqa: E402

STYLE = """
window { background: #203040; color: #ffffff; }
popover > contents { background: #ff00ff; color: #000000; }
.flash { background: #ffffff; }
"""


class Window(Gtk.Application):
    def __init__(self, log_path: str, title: str, options: list[str]) -> None:
        super().__init__(application_id=None)
        self.log = open(log_path, "w", buffering=1)
        self.title, self.options, self.frames = title, options, 0

    def note(self, **values) -> None:
        self.log.write(json.dumps({"t": time.clock_gettime_ns(time.CLOCK_REALTIME) // 1000, **values}) + "\n")

    def do_activate(self) -> None:
        style = Gtk.CssProvider()
        style.load_from_string(STYLE)
        Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), style, 800)
        self.window = Gtk.ApplicationWindow(application=self, title=self.title, default_width=500, default_height=350)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        self.counter = Gtk.Label(label="0")
        entry = Gtk.Entry()
        entry.connect("changed", lambda widget: self.note(text=widget.get_text()))
        self.box = Gtk.Box(height_request=120)
        menu = Gtk.MenuButton(label="menu", popover=self.menu())
        for child in (self.counter, entry, self.box, menu):
            box.append(child)
        self.window.set_child(box)
        self.watch_input()
        if "animate" in self.options:
            self.window.add_tick_callback(self.tick)
        if "menu" in self.options:
            GLib.timeout_add(800, lambda: menu.popup() and False)
        GLib.timeout_add(1000, self.report)
        self.window.present()

    def menu(self) -> Gtk.Popover:
        items = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        for number in range(14):
            items.append(Gtk.Label(label=f"menu item number {number}"))
        return Gtk.Popover(child=items)

    def watch_input(self) -> None:
        capture = Gtk.PropagationPhase.CAPTURE
        key = Gtk.EventControllerKey(propagation_phase=capture)
        key.connect("key-pressed", self.key_pressed)
        key.connect("key-released", lambda _, value, code, state: self.note(up=Gdk.keyval_name(value), code=code))
        motion = Gtk.EventControllerMotion(propagation_phase=capture)
        motion.connect("enter", lambda _, x, y: self.note(enter=[round(x, 1), round(y, 1)]))
        motion.connect("motion", lambda _, x, y: self.note(move=[round(x, 1), round(y, 1)]))
        motion.connect("leave", lambda _: self.note(leave=True))
        click = Gtk.GestureClick(button=0, propagation_phase=capture)
        click.connect("pressed", lambda g, n, x, y: self.note(
            press=g.get_current_button(), clicks=n, at=[round(x, 1), round(y, 1)]))
        click.connect("released", lambda g, n, x, y: self.note(release=g.get_current_button(), clicks=n))
        scroll = Gtk.EventControllerScroll(
            flags=Gtk.EventControllerScrollFlags.BOTH_AXES, propagation_phase=capture)
        scroll.connect("scroll", lambda _, dx, dy: self.note(scroll=[round(dx, 3), round(dy, 3)]) or True)
        for controller in (key, motion, click, scroll):
            self.window.add_controller(controller)

    def key_pressed(self, _controller, value: int, code: int, state: Gdk.ModifierType) -> bool:
        self.note(key=Gdk.keyval_name(value), code=code, state=int(state))
        if self.box.has_css_class("flash"):
            self.box.remove_css_class("flash")
        else:
            self.box.add_css_class("flash")
        return False

    def tick(self, _widget, _clock) -> bool:
        self.frames += 1
        self.counter.set_label(str(self.frames))
        return True

    def report(self) -> bool:
        surface = self.window.get_surface()
        self.note(frames=self.frames, size=[self.window.get_width(), self.window.get_height()],
                  scale=surface.get_scale() if surface else 0, active=self.window.is_active())
        return True


if __name__ == "__main__":
    Window(sys.argv[1], sys.argv[2], sys.argv[3:]).run([])
