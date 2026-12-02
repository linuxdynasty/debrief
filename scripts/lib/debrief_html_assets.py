#!/usr/bin/env python3
"""Loader for offline CSS and vanilla JS assets for the /debrief v2 HTML report."""
import os

from debrief_fonts import FONT_FACE_CSS  # noqa: E402

_ASSETS_DIR = os.path.normpath(
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "assets")
)


def _read_asset(filename):
    """Read a UTF-8 asset file from scripts/assets/ with a clear missing-file error."""
    path = os.path.join(_ASSETS_DIR, filename)
    if not os.path.isfile(path):
        raise FileNotFoundError(
            f"Missing debrief HTML report asset: {path} "
            f"(expected {filename!r} under {_ASSETS_DIR}; "
            "ensure scripts/assets/ is packaged and staged alongside scripts/lib/)"
        )
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def load_report_css(include_fonts=True):
    """Return the full report stylesheet, optionally prefixed with embedded @font-face rules."""
    css = _read_asset("report.css")
    if not include_fonts:
        return css
    return f"{FONT_FACE_CSS}\n{css}" if FONT_FACE_CSS else css


def load_report_js():
    """Return the vanilla JS report interactivity bundle."""
    return _read_asset("report.js")


REPORT_CSS = load_report_css()
REPORT_JS = load_report_js()
