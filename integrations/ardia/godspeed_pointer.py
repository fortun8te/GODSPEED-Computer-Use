"""Resolve a supplied frozen point to an observation-local element ID.

The producer supplies a complete window census and all target-window hit
regions, including blockers. Regions use desktop logical points with a
top-left origin direction (x grows right, y grows down). The sampled point
uses physical pixels relative to the target window's top-left corner, at one
uniform scale. Unsupported transforms and incomplete evidence must be
represented as incomplete observations. Rectangles are half-open.

Both times are integer milliseconds from the same clock. A match describes
only the supplied observation and does not authorize or verify any action.
"""

from fractions import Fraction

MAX_AGE_MS = 1_000
MAX_WINDOWS = 256
MAX_ELEMENTS = 4_096
MAX_INTEGER = (1 << 53) - 1
MAX_COORDINATE = 10_000_000
STATES = ("clear", "hidden", "overlay", "clipped", "secure", "occluded")

_ID = {"type": "string", "pattern": "^[A-Za-z0-9._:-]{1,128}$", "maxLength": 128}
_STAMP = {"type": "integer", "minimum": 0, "maximum": MAX_INTEGER}
_COORDINATE = {"type": "number", "minimum": -MAX_COORDINATE, "maximum": MAX_COORDINATE}
_BOOL = {"type": "boolean"}


def _object(**fields):
    return {"type": "object", "properties": fields, "required": list(fields), "additionalProperties": False}


def _array(items, minimum, maximum):
    return {"type": "array", "items": items, "minItems": minimum, "maxItems": maximum}


_POINT = _array(_COORDINATE, 2, 2)
_RECT = _array(_COORDINATE, 4, 4)
_REGION = {"id": _ID, "rect": _RECT, "state": {"type": "string", "enum": list(STATES)}}
_POINTER = _object(sequence=_STAMP, window_id=_ID, pixels=_POINT, origin=_POINT,
                   scale={"type": "number", "minimum": .25, "maximum": 8}, visible=_BOOL)
_WINDOW = _object(**_REGION)
_ELEMENT = _object(**_REGION, window_id=_ID)
_OBSERVATION = _object(sequence=_STAMP, captured_at_ms=_STAMP, complete=_BOOL, pointer=_POINTER,
                       windows=_array(_WINDOW, 1, MAX_WINDOWS), elements=_array(_ELEMENT, 0, MAX_ELEMENTS))
INPUT_SCHEMA = _object(target_window_id=_ID, expected_sequence=_STAMP, now_ms=_STAMP,
                       max_age_ms={"type": "integer", "minimum": 1, "maximum": MAX_AGE_MS},
                       observation=_OBSERVATION)

_ID_CHARACTERS = frozenset("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-")


def _identifier(value):
    return type(value) is str and 1 <= len(value) <= 128 and all(c in _ID_CHARACTERS for c in value)


def _number(value, minimum, maximum):
    return type(value) in (int, float) and minimum <= value <= maximum


def _stamp(value):
    return type(value) is int and 0 <= value <= MAX_INTEGER


def _keys(value, schema):
    return type(value) is dict and value.keys() == schema["properties"].keys()


def _coordinates(value, size):
    return (type(value) is list and len(value) == size
            and all(_number(part, -MAX_COORDINATE, MAX_COORDINATE) for part in value))


def _bounds(rect):
    if not _coordinates(rect, 4):
        return None
    x, y, width, height = rect
    right, bottom = x + width, y + height
    if right <= x or bottom <= y:
        return None
    # Preserve the exact represented edges when two rectangles abut.
    if type(width) is float or type(x) is float:
        right = Fraction(x) + Fraction(width)
    if type(height) is float or type(y) is float:
        bottom = Fraction(y) + Fraction(height)
    return x, y, right, bottom


def _contains(bounds, point):
    left, top, right, bottom = bounds
    x, y = point
    return left <= x < right and top <= y < bottom


def _regions(rows, schema, maximum):
    if type(rows) is not list or len(rows) > maximum:
        return None
    regions = {}
    for row in rows:
        if not _keys(row, schema) or not _identifier(row["id"]) or row["id"] in regions:
            return None
        bounds = _bounds(row["rect"])
        if bounds is None or row["state"] not in STATES:
            return None
        regions[row["id"]] = (bounds, row["state"])
    return regions


def _uncertain(reason):
    return {"status": "uncertain", "reason": reason}


def resolve(doc: dict) -> dict:
    """Return one observation-local ID, or an explicit abstention."""
    invalid = _uncertain("invalid_observation")
    if (not _keys(doc, INPUT_SCHEMA) or not _identifier(doc["target_window_id"])
            or not _stamp(doc["expected_sequence"]) or not _stamp(doc["now_ms"])
            or type(doc["max_age_ms"]) is not int or not 1 <= doc["max_age_ms"] <= MAX_AGE_MS):
        return invalid
    observation = doc["observation"]
    if (not _keys(observation, _OBSERVATION) or not _stamp(observation["sequence"])
            or not _stamp(observation["captured_at_ms"]) or type(observation["complete"]) is not bool):
        return invalid
    pointer = observation["pointer"]
    if (not _keys(pointer, _POINTER) or not _stamp(pointer["sequence"])
            or not _identifier(pointer["window_id"]) or type(pointer["visible"]) is not bool
            or not _coordinates(pointer["origin"], 2) or not _coordinates(pointer["pixels"], 2)
            or not _number(pointer["scale"], .25, 8)):
        return invalid

    if not observation["complete"]:
        return _uncertain("incomplete_observation")
    age = doc["now_ms"] - observation["captured_at_ms"]
    if (not 0 <= age <= doc["max_age_ms"]
            or not doc["expected_sequence"] == observation["sequence"] == pointer["sequence"]):
        return _uncertain("stale_observation")
    if not pointer["visible"]:
        return _uncertain("hidden_pointer")

    windows = _regions(observation["windows"], _WINDOW, MAX_WINDOWS)
    elements = _regions(observation["elements"], _ELEMENT, MAX_ELEMENTS)
    if not windows or elements is None:
        return invalid

    target = doc["target_window_id"]
    if (target != pointer["window_id"] or target not in windows
            or any(row["window_id"] != target for row in observation["elements"])):
        return _uncertain("window_mismatch")
    target_bounds, target_state = windows[target]
    if target_state != "clear":
        return _uncertain("blocked_window")
    if tuple(pointer["origin"]) != target_bounds[:2]:
        return _uncertain("origin_mismatch")
    origin_x, origin_y = pointer["origin"]
    pixel_x, pixel_y = pointer["pixels"]
    scale = Fraction(pointer["scale"])
    # Subpixel offsets must survive translation, including on negative-origin displays.
    point = Fraction(origin_x) + Fraction(pixel_x) / scale, Fraction(origin_y) + Fraction(pixel_y) / scale
    if not _contains(target_bounds, point):
        return _uncertain("point_outside_window")
    if any(key != target and _contains(bounds, point) for key, (bounds, _) in windows.items()):
        return _uncertain("overlapping_windows")

    matches = []
    left, top, right, bottom = target_bounds
    for element_id, (bounds, state) in elements.items():
        if not _contains(bounds, point):
            continue
        x1, y1, x2, y2 = bounds
        if state != "clear" or not (left <= x1 < x2 <= right and top <= y1 < y2 <= bottom):
            return _uncertain("blocked_element")
        matches.append(element_id)
    if len(matches) == 1:
        return {"status": "matched", "id": matches[0]}
    return _uncertain("ambiguous_elements" if matches else "no_element")
