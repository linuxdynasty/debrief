#!/usr/bin/env python3
"""Shared HTML escaping, compact numeric/percent formatting, and cache-rate helpers."""
import html
import math

from debrief_common import safe_float


def html_escape(val):
    """HTML-escape ``val`` (including quotes), rendering ``None`` as ``""``."""
    return html.escape(str(val if val is not None else ""), quote=True)


e = html_escape
_e = html_escape


def fmt_tokens(val, *, none_str="0", billion_decimals=1, keep_small_decimals=False):
    """Format a token count compactly (e.g. ``1.2B``, ``45.3M``, ``12.5k``, ``850``, ``0``).

    Args:
        val: Numeric value (int/float/numeric string) or None.
        none_str: Fallback string when ``val`` is None, bool, non-numeric, or non-finite.
        billion_decimals: Decimal places for >=1B values (default 1 -> ``1.0B``).
        keep_small_decimals: Keep 2 decimal places for non-integer values < 1000.
    """
    if isinstance(val, bool) or val is None:
        return none_str
    try:
        num = float(val)
    except (TypeError, ValueError):
        return none_str
    if not math.isfinite(num):
        return none_str
    sign = "-" if num < 0 else ""
    mag = abs(num)
    if mag >= 1_000_000_000:
        return f"{sign}{mag / 1_000_000_000.0:.{billion_decimals}f}B"
    if mag >= 1_000_000:
        return f"{sign}{mag / 1_000_000.0:.1f}M"
    if mag >= 1_000:
        return f"{sign}{mag / 1_000.0:.1f}k"
    if keep_small_decimals and mag != int(mag):
        if round(mag, 2) == 0:
            return "0.00"
        return f"{sign}{mag:.2f}"
    rounded = int(round(mag))
    return "0" if rounded == 0 else f"{sign}{rounded}"


fmt_tok = fmt_tokens
_fmt_tok = fmt_tokens


def fmt_pct(val, *, decimals=1, scale_ratio=False, none_str="—", width=0):
    """Format a percentage or 0..1 ratio consistently.

    Args:
        val: Numeric percentage (or 0..1 ratio when ``scale_ratio`` is truthy), or None.
        decimals: Decimal places (``0`` formats as rounded integer ``80%``).
        scale_ratio: ``True`` always multiplies by 100; ``"auto"`` multiplies values in ``[0, 1]``.
        none_str: Fallback returned when ``val`` is None, bool, non-numeric, or non-finite.
        width: Optional minimum field width before ``%`` (e.g. ``3`` -> ``" 87%"``).
    """
    if isinstance(val, bool) or val is None:
        return none_str
    try:
        num = float(val)
    except (TypeError, ValueError):
        return none_str
    if not math.isfinite(num):
        return none_str
    if scale_ratio == "auto":
        if 0.0 <= num <= 1.0:
            num *= 100.0
    elif scale_ratio:
        num *= 100.0
    if decimals == 0:
        rounded = int(round(num))
        return f"{rounded:{width}d}%" if width > 0 else f"{rounded}%"
    return f"{num:{width}.{decimals}f}%" if width > 0 else f"{num:.{decimals}f}%"


def extract_cache_pct(agg, *, as_percent=False, decimals=None):
    """Compute weighted prompt cache hit ratio (0..1) or percentage (0..100) from an aggregate.

    Reads ``session_health.cache_by_harness`` first (weighted by ``tokens_in``), then falls back
    to ``skill_costs.totals`` supporting both v11+ ``tokens_in_total`` and legacy ``tokens_in``
    while bounding the denominator by ``max(tokens_in_raw, cache_read + cache_write)``.

    Returns:
        Ratio in ``[0.0, 1.0]`` when ``as_percent=False`` (default), percentage in ``[0.0, 100.0]``
        when ``as_percent=True``, or ``None`` when no cache telemetry is available.
    """
    agg = agg if isinstance(agg, dict) else {}
    sh = agg.get("session_health") or {}
    cbh = sh.get("cache_by_harness") or {}
    c_hits, c_tot = 0.0, 0.0
    if isinstance(cbh, dict):
        for row in cbh.values():
            if not isinstance(row, dict):
                continue
            tin = max(0.0, safe_float(row.get("tokens_in"), 0.0))
            hpct = row.get("cache_hit_pct")
            if tin > 0 and hpct is not None and not isinstance(hpct, bool):
                pct_val = safe_float(hpct, -1.0)
                if pct_val >= 0.0:
                    c_hits += tin * min(1.0, pct_val / 100.0)
                    c_tot += tin
    if c_tot <= 0:
        totals = (agg.get("skill_costs") or {}).get("totals") or {}
        if isinstance(totals, dict):
            raw_in = totals.get("tokens_in_total")
            if raw_in is None:
                raw_in = totals.get("tokens_in")
            tin_raw = max(0.0, safe_float(raw_in, 0.0))
            cr = max(0.0, safe_float(totals.get("tokens_cache_read"), 0.0))
            cw = max(0.0, safe_float(totals.get("tokens_cache_write"), 0.0))
            denom = max(tin_raw, cr + cw)
            if denom > 0 and cr > 0:
                c_hits, c_tot = min(cr, denom), denom
    if c_tot <= 0:
        return None
    ratio = min(1.0, max(0.0, c_hits / c_tot))
    val = ratio * 100.0 if as_percent else ratio
    return round(val, decimals) if decimals is not None else val
