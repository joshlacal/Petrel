#!/usr/bin/env python3
"""Records every Swift template render of the Python generator, for
`petrel-gen-swift replay-renders`.

    python3 SwiftGenerator/Scripts/record-renders.py OUT_DIR [MANIFEST]

The Python generator runs on a scratch copy of the repository, so the working tree
is not touched. For each lexicon it writes OUT_DIR/<id>.json holding every
template call (`t` template, `ctx` context, `out` rendered text) and the
generator's final `result`. Tuples are written as {"__tuple__": [...]}.
"""
import asyncio
import json
import os
import shutil
import sys
import tempfile

if len(sys.argv) not in (2, 3):
    sys.exit(__doc__)
out_dir = os.path.abspath(sys.argv[1])
manifest = sys.argv[2] if len(sys.argv) == 3 else 'generator/manifests/petrel-core.json'
repo = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
scratch = os.path.join(tempfile.mkdtemp(prefix='petrel-renders-'), 'petrel')
shutil.copytree(repo, scratch, ignore=shutil.ignore_patterns('.build', '.git', '.jj'))
sys.path.insert(0, os.path.join(scratch, 'generator'))
os.chdir(scratch)
os.makedirs(out_dir, exist_ok=True)

import jinja2  # noqa: E402
import swift_code_generator  # noqa: E402

state = {'id': None, 'calls': [], 'unsupported': set()}


def plain(value):
    if isinstance(value, tuple):
        return {'__tuple__': [plain(item) for item in value]}
    if isinstance(value, dict):
        return {str(key): plain(item) for key, item in value.items()}
    if isinstance(value, list):
        return [plain(item) for item in value]
    if isinstance(value, (str, int, bool)) or value is None:
        return value
    state['unsupported'].add(type(value).__name__)
    return {'__unsupported__': type(value).__name__}


original_render = jinja2.Template.render


def render(self, *args, **kwargs):
    output = original_render(self, *args, **kwargs)
    if state['id'] is not None:
        state['calls'].append({'t': self.name, 'ctx': plain(dict(*args, **kwargs)), 'out': output})
    return output


original_convert = swift_code_generator.SwiftCodeGenerator.convert


def convert(self, *args, **kwargs):
    lexicon_id = self.lexicon.get('id')
    state['id'], state['calls'] = lexicon_id, []
    result = original_convert(self, *args, **kwargs)
    with open(os.path.join(out_dir, f'{lexicon_id}.json'), 'w') as handle:
        json.dump({'id': lexicon_id, 'calls': state['calls'], 'result': result}, handle, indent=1)
    state['id'] = None
    return result


jinja2.Template.render = render
swift_code_generator.SwiftCodeGenerator.convert = convert

from main import run_manifest  # noqa: E402

graph = 'generator/package-graph.json'
asyncio.run(run_manifest(manifest, 'swift', graph_path=graph if os.path.exists(graph) else None))
shutil.rmtree(os.path.dirname(scratch))
if state['unsupported']:
    sys.exit(f"contexts held values the recording cannot represent: {sorted(state['unsupported'])}")
