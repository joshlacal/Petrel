#!/usr/bin/env python3
"""Write a copy of a fixture with every object's `$type` key moved first.

Real AppView responses often put `$type` last. This copy isolates what that
ordering costs a streaming decoder that dispatches unions on `$type`.

Usage: python3 -I Scripts/make_type_first_fixture.py IN.json OUT.json
"""
import json
import sys


def reorder(value):
    if isinstance(value, dict):
        items = [(k, reorder(v)) for k, v in value.items()]
        items.sort(key=lambda kv: kv[0] != "$type")  # stable: only $type moves
        return dict(items)
    if isinstance(value, list):
        return [reorder(v) for v in value]
    return value


with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(reorder(data), f, ensure_ascii=False, separators=(",", ":"))
