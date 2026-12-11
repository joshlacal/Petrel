"""JSON reading and writing for the generator, using only the standard library.

The generator used orjson until it was dropped for the standard ``json`` module.
These helpers keep orjson's observable behaviour for Lexicon and manifest input:

* ``loads`` accepts UTF-8 bytes or ``str``, rejects invalid UTF-8, a byte order
  mark, ``NaN``/``Infinity`` and numbers that overflow to infinity.
* ``dumps_compact`` writes the same compact, non-ASCII-preserving text that
  ``orjson.dumps(value).decode("utf-8")`` produced, so bundled Lexicon documents
  stay byte-identical.
"""

import json
import math
from typing import Any


def _reject_constant(name: str) -> Any:
    raise ValueError(f"JSON constant {name} is not allowed")


def _parse_finite_float(text: str) -> float:
    value = float(text)
    if not math.isfinite(value):
        raise ValueError(f"JSON number {text} is not a finite double")
    return value


def loads(payload: bytes | bytearray | str) -> Any:
    if isinstance(payload, (bytes, bytearray)):
        payload = bytes(payload).decode("utf-8")
    if payload.startswith("﻿"):
        raise ValueError("JSON input must not start with a byte order mark")
    return json.loads(
        payload,
        parse_constant=_reject_constant,
        parse_float=_parse_finite_float,
    )


def dumps_compact(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
