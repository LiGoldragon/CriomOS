"""The registry's editor (vision:nix-builds:0).

The registry is a profile on the builder. Each of its generations is a link
farm with one link per kept build, named by the build's label. This tool is
the registry's only editor. It takes one datom:

    Keep.{ label /nix/store/... }   lists the build under the label, or moves the label to it
    Release.label                   removes the label

and answers with one datom:

    Kept.{ label path }    the label is listed
    Released.label         the label is removed
    NotListed.label        nothing to release
    Unnamable.label        the label cannot name a link
    Unbuilt.«error»        Nix did not build the next generation
    Unreadable.«request»   the request is not one of the two

It holds the profile's lock, the one Nix takes, from reading the current
generation until the next one is set.

Its first argument is its settings file, which store-collection.nix writes.
"""

import fcntl
import json
import os
import subprocess
import sys

import datom


class ProfileLock:
    """An exclusive flock on <profile>.lock. When the holder has deleted the
    file in the meantime, as Nix does, the lock is taken again."""

    def __init__(self, profile):
        self.path = profile + ".lock"

    def __enter__(self):
        while True:
            descriptor = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o600)
            fcntl.flock(descriptor, fcntl.LOCK_EX)
            if os.fstat(descriptor).st_size == 0:
                self.descriptor = descriptor
                return self
            os.close(descriptor)

    def __exit__(self, *_):
        os.close(self.descriptor)


class Registry:
    def __init__(self, settings):
        self.settings = settings
        self.profile = settings["registry"]

    def entries(self):
        if not os.path.isdir(self.profile):
            return {}
        return {
            label: os.readlink(os.path.join(self.profile, label))
            for label in os.listdir(self.profile)
        }

    def set(self, entries):
        """Builds the next generation, sets the profile to it, and returns Nix's error, if any."""
        result = subprocess.run(
            [
                self.settings["nix"], "build", "--no-link", "--profile", self.profile,
                "--file", self.settings["expression"],
                "--argstr", "name", os.path.basename(self.profile),
                "--argstr", "links", json.dumps(entries),
                "--argstr", "python", self.settings["python"],
                "--argstr", "linkFarm", self.settings["linkFarm"],
            ],
            capture_output=True,
            text=True,
        )
        if result.returncode == 0:
            return None
        lines = [line for line in result.stderr.splitlines() if line.strip()]
        return lines[-1] if lines else str(result.returncode)

    def keep(self, label, path):
        with ProfileLock(self.profile):
            entries = self.entries()
            entries[label] = path
            error = self.set(entries)
        if error is not None:
            return f"Unbuilt.{datom.string(error)}", False
        return f"Kept.{{ {datom.string(label)} {datom.string(path)} }}", True

    def release(self, label):
        with ProfileLock(self.profile):
            entries = self.entries()
            if label not in entries:
                return f"NotListed.{datom.string(label)}", True
            del entries[label]
            error = self.set(entries)
        if error is not None:
            return f"Unbuilt.{datom.string(error)}", False
        return f"Released.{datom.string(label)}", True


def nameable(label):
    return label not in (".", "..") and "/" not in label and "\0" not in label


def answer(registry, request):
    try:
        reader = datom.Reader(request)
        name, carries = reader.head()
        if name == "Keep" and carries:
            reader.expect("{")
            label = reader.string()
            path = reader.string()
            reader.expect("}")
        elif name == "Release" and carries:
            label = reader.string()
        else:
            raise datom.Unreadable(request)
        if not reader.finished():
            raise datom.Unreadable(request)
    except datom.Unreadable:
        return f"Unreadable.{datom.string(request)}", False
    if not nameable(label):
        return f"Unnamable.{datom.string(label)}", False
    return registry.keep(label, path) if name == "Keep" else registry.release(label)


def main(settings_path, request):
    with open(settings_path) as settings_file:
        settings = json.load(settings_file)
    reply, done = answer(Registry(settings), request)
    print(reply)
    sys.exit(0 if done else 1)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
