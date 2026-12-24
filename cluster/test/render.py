"""Render an e2e fixture without interpreting runtime strings as YAML."""

import json
import sys
from pathlib import Path
from string import Template

import yaml


def render(fixture, **values):
    def expand(value):
        if isinstance(value, str):
            return Template(value).substitute(values)
        if isinstance(value, list):
            return [expand(item) for item in value]
        if isinstance(value, dict):
            return {key: expand(item) for key, item in value.items()}
        return value

    path = Path(__file__).with_name("fixtures") / f"{fixture}.yaml"
    return expand(yaml.safe_load(path.read_text()))


if __name__ == "__main__":
    print(json.dumps(render(sys.argv[1], **dict(arg.split("=", 1) for arg in sys.argv[2:]))))
