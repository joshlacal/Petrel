"""Read lexicons from the Swift generator's shared lexicon model instead of disk.

`petrel-gen-swift --model-out FILE` writes every lexicon directory a manifest names
as one JSON file: each directory with its documents in the order `load_lexicons`
walks them, each document with its own key order. With PETREL_LEXICON_MODEL=FILE
set, `load_lexicons` takes its documents from that file, so the Rust and Kotlin
generators run on exactly what the Swift generator loaded and validated, and the
two can't read different lexicons. Filtering (excluded namespaces, emit shadowing
reference) and type registration stay in `load_lexicons`, unchanged.
"""

import os

import json_io

MODEL_ENV = "PETREL_LEXICON_MODEL"
MODEL_FORMAT = "petrel-lexicon-model"
MODEL_VERSION = 1

_cache: dict[str, dict[str, list[tuple[str, dict]]]] = {}


def model_path() -> str | None:
    path = os.environ.get(MODEL_ENV)
    return path or None


def _load(path: str) -> dict[str, list[tuple[str, dict]]]:
    cached = _cache.get(path)
    if cached is not None:
        return cached
    with open(path, "rb") as handle:
        model = json_io.loads(handle.read())
    if not isinstance(model, dict) or model.get("format") != MODEL_FORMAT:
        raise ValueError(f"{path} is not a Petrel lexicon model")
    if model.get("version") != MODEL_VERSION:
        raise ValueError(f"{path}: unsupported lexicon model version {model.get('version')!r}")
    directories: dict[str, list[tuple[str, dict]]] = {}
    for entry in model.get("directories", []):
        directory = os.path.realpath(entry["directory"])
        documents = []
        for document in entry["documents"]:
            if not isinstance(document.get("lexicon"), dict):
                raise ValueError(f"{path}: {document.get('path')!r} is not a Lexicon document")
            documents.append((document["path"], document["lexicon"]))
        directories[directory] = documents
    _cache[path] = directories
    return directories


def documents_in(folder_path: str) -> list[tuple[str, dict]] | None:
    """The documents of `folder_path` in walk order, or None when no model is set."""
    path = model_path()
    if path is None:
        return None
    directories = _load(path)
    resolved = os.path.realpath(folder_path)
    if resolved not in directories:
        raise ValueError(
            f"{MODEL_ENV}={path} has no lexicon directory {folder_path!r}; "
            "export the model from the same manifest"
        )
    return directories[resolved]
