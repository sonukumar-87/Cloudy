"""Find a neighbouring physical display in a top-left desktop coordinate space."""

DIRECTIONAL = frozenset(("left_display", "right_display", "above_display", "below_display"))


def directional_index(rects, current, layout):
    """Return one physical neighbour or None. Never wrap to the opposite side.

    Coordinates are integer screen pixels, including the taskbar/dock. Native
    callers still place the window inside the chosen monitor's *work* area.
    """
    if (type(layout) is not str or layout not in DIRECTIONAL or type(current) is not int
            or not isinstance(rects, (tuple, list)) or not 0 <= current < len(rects)):
        return None
    horizontal = layout in ("left_display", "right_display")
    negative = layout in ("left_display", "above_display")
    spans = []
    for rect in rects:
        if (not isinstance(rect, (tuple, list)) or len(rect) != 4
                or any(type(value) is not int for value in rect)):
            return None
        x, y, w, h = rect
        if w <= 0 or h <= 0:
            return None
        start, end, low, high = (x, x + w, y, y + h) if horizontal else (y, y + h, x, x + w)
        if any(start < b and end > a and low < d and high > c for a, b, c, d in spans):
            return None  # Mirrored or overlapping outputs have no unique owner.
        spans.append((start, end, low, high))

    start, end, low, high = spans[current]
    best = choice = None
    for index, (a, b, c, d) in enumerate(spans):
        gap = start - b if negative else a - end
        overlap = min(high, d) - max(low, c)
        if gap < 0 or overlap <= 0:
            continue
        rank = (gap, -overlap, abs((c + d) - (low + high)))
        if best is None or rank < best:
            best, choice = rank, index
        elif rank == best:
            choice = None
    return choice
