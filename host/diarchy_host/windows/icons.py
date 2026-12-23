"""The icon of an application, found as a desktop would: its desktop entry, then the icon themes."""
from __future__ import annotations

import os
import re
import subprocess
from functools import lru_cache
from pathlib import Path

from diarchy_host.common import AgentError, config_home, home, resolve_bin, run

_SIZE_DIR = re.compile(r"(\d+)(?:x\d+)?(?:@(\d+)x?)?")
_PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
_MAX_BYTES = 1 << 20


def _data_dirs() -> list[Path]:
    """Also the flatpak exports, which a session adds to XDG_DATA_DIRS and an SSH login does not."""
    own = Path(os.environ.get("XDG_DATA_HOME") or home() / ".local/share")
    shared = (os.environ.get("XDG_DATA_DIRS") or "/usr/local/share:/usr/share").split(":")
    flatpak = [own / "flatpak/exports/share", Path("/var/lib/flatpak/exports/share")]
    return list(dict.fromkeys([own, *flatpak, *(Path(entry) for entry in shared if entry)]))


def _entry(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    section = None
    try:
        lines = path.read_text(errors="replace").splitlines()
    except OSError:
        return values
    for line in lines:
        if line.startswith("["):
            section = line.strip()
        elif section == "[Desktop Entry]" and "=" in line:
            key, _, value = line.partition("=")
            values.setdefault(key.strip(), value.strip())
    return values


def desktop_icon(application_class: str) -> str | None:
    """`Icon=` of the desktop entry that fits the class best: StartupWMClass, then the file's name, then `Name=`."""
    wanted = application_class.lower()
    best: tuple[int, str] | None = None
    seen: set[str] = set()
    for base in _data_dirs():
        root = base / "applications"
        for path in sorted(root.rglob("*.desktop")):
            identifier = "-".join(path.relative_to(root).parts)[:-len(".desktop")]
            if identifier in seen:
                continue  # an earlier directory overrides this entry
            seen.add(identifier)
            entry = _entry(path)
            fits = (entry.get("StartupWMClass") == application_class,
                    entry.get("StartupWMClass", "").lower() == wanted, identifier == application_class,
                    identifier.lower() == wanted, entry.get("Name", "").lower() == wanted,
                    identifier.rsplit(".", 1)[-1].lower() == wanted)
            if entry.get("Icon") and any(fits):
                rank = fits.index(True)
                if best is None or rank < best[0]:
                    best = rank, entry["Icon"]
    return best[1] if best else None


def _current_theme() -> str:
    try:
        result = run([resolve_bin("GSETTINGS_BIN", "gsettings"), "get", "org.gnome.desktop.interface", "icon-theme"],
                     timeout=2.0)
        if result.returncode == 0 and (name := result.stdout.strip().strip("'")):
            return name
    except AgentError:
        pass
    settings = _entry_value(config_home() / "gtk-3.0/settings.ini", "gtk-icon-theme-name")
    return settings or "hicolor"


def _entry_value(path: Path, key: str) -> str | None:
    try:
        lines = path.read_text(errors="replace").splitlines()
    except OSError:
        return None
    for line in lines:
        name, separator, value = line.partition("=")
        if separator and name.strip() == key:
            return value.strip()
    return None


def _theme_roots() -> list[Path]:
    return [home() / ".icons", *(base / "icons" for base in _data_dirs())]


def _theme_chain(name: str) -> list[str]:
    chain, queue = [], [name]
    while queue:
        theme = queue.pop(0)
        if theme in chain or "/" in theme:
            continue
        chain.append(theme)
        for root in _theme_roots():
            if inherits := _entry_value(root / theme / "index.theme", "Inherits"):
                queue += [parent.strip() for parent in inherits.split(",")]
                break
    return [theme for theme in chain if theme != "hicolor"] + ["hicolor"]


@lru_cache(maxsize=16)
def _theme_index(theme: str) -> dict[str, list[tuple[int, Path]]]:
    """Every icon of a theme by name, with the size its directory stands for (0: scalable)."""
    index: dict[str, list[tuple[int, Path]]] = {}
    for root in _theme_roots():
        for directory, _, files in os.walk(root / theme, followlinks=True):
            size = 0
            for part in Path(directory).relative_to(root / theme).parts:
                if match := _SIZE_DIR.fullmatch(part):
                    size = int(match[1]) * int(match[2] or 1)
            for file in files:
                stem, dot, extension = file.rpartition(".")
                if dot and extension in ("png", "svg"):
                    index.setdefault(stem, []).append((size, Path(directory) / file))
    return index


def _find_file(name: str, size: int) -> Path | None:
    """The smallest PNG that is large enough, else an SVG, else the largest PNG."""
    themes = _theme_chain(_current_theme())
    candidates = next((found for theme in themes if (found := _theme_index(theme).get(name))), None)
    if candidates is None:
        pixmaps = [base / "pixmaps" for base in _data_dirs()]
        return next((path for directory in pixmaps for extension in ("png", "svg")
                     if (path := directory / f"{name}.{extension}").is_file()), None)
    enough = [(length, path) for length, path in candidates if path.suffix == ".png" and length >= size]
    if enough:
        return min(enough)[1]
    vectors = [path for _, path in candidates if path.suffix == ".svg"]
    return vectors[0] if vectors else max(candidates)[1]


def _as_png(path: Path, size: int) -> bytes | None:
    if path.suffix == ".svg":
        try:
            result = subprocess.run(
                [resolve_bin("RSVG_BIN", "rsvg-convert"), "-w", str(size), "-h", str(size), "-a", str(path)],
                capture_output=True, timeout=5, check=False)
        except (OSError, subprocess.TimeoutExpired):
            return None
        data = result.stdout if result.returncode == 0 else b""
    else:
        try:
            data = path.read_bytes()
        except OSError:
            return None
    return data if data.startswith(_PNG_MAGIC) and len(data) <= _MAX_BYTES else None


@lru_cache(maxsize=256)
def png(application_class: str, size: int) -> bytes | None:
    named = desktop_icon(application_class)
    # Only a desktop entry may name a file; what the Mac sends is a name in a theme.
    if named and named.startswith("/") and Path(named).is_file() and (data := _as_png(Path(named), size)):
        return data
    for name in (named, application_class, application_class.lower()):
        if name and "/" not in name and (path := _find_file(name, size)) and (data := _as_png(path, size)):
            return data
    return None
