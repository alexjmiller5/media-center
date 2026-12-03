"""Owned capture receipts on a volume with one serialized writer."""

import json
import os
import re
from pathlib import Path
from tempfile import NamedTemporaryFile


class CaptureStore:
    def __init__(self, directory, commit):
        self.directory = Path(directory)
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.commit = commit

    def _path(self, key):
        if not isinstance(key, str) or not re.fullmatch(r"media-capture:[0-9a-f]{64}", key):
            raise ValueError("Invalid capture journal key")
        return self.directory / (key.removeprefix("media-capture:") + ".json")

    def __getitem__(self, key):
        try:
            return json.loads(self._path(key).read_text(encoding="utf-8"))
        except FileNotFoundError:
            raise KeyError(key) from None

    def get(self, key, default=None):
        try:
            return self[key]
        except KeyError:
            return default

    def __setitem__(self, key, value):
        dest = self._path(key)
        scratch = None
        try:
            with NamedTemporaryFile(
                dir=self.directory,
                mode="w",
                encoding="utf-8",
                delete=False,
            ) as file:
                scratch = Path(file.name)
                json.dump(value, file, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
                file.flush()
                os.fsync(file.fileno())
            scratch.replace(dest)
            self.commit()
        finally:
            if scratch is not None:
                scratch.unlink(missing_ok=True)
