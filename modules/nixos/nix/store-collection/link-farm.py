"""Builds one generation of the registry, inside the Nix sandbox. The
generation is a directory with one link per kept build, named by its label."""

import json
import os

with open(os.environ["NIX_ATTRS_JSON_FILE"]) as attributes_file:
    attributes = json.load(attributes_file)

out = attributes["outputs"]["out"]
os.mkdir(out)
for label, path in attributes["links"].items():
    os.symlink(path, os.path.join(out, label))
