"""The Nix store's collector (vision:nix-builds:0).

It is started at every store write. While free space is at or above the
node's Low watermark it exits at once. Below Low it does four things:

- it folds the builds recorded since its last run into its ledger;
- it prunes every profile to its kept generations;
- it unregisters every indirect root that is not a kept kind;
- it deletes dead paths, least used first, until free space reaches High.

Its one argument is its settings file, which store-collection.nix writes.
Each report is one datom on one line, at notice priority.
"""

import json
import os
import re
import subprocess
import sys
import time

import datom

GIBIBYTE = 1 << 30
DAY = 86400
GENERATION = re.compile(r"^(.+)-(\d+)-link$")


def report(text):
    print(f"<5>{text}", flush=True)


def free_bytes(store):
    stats = os.statvfs(store)
    return stats.f_bavail * stats.f_frsize


def run(command, given=None):
    return subprocess.run(command, input=given, capture_output=True, text=True)


def last_line(text):
    lines = [line for line in text.splitlines() if line.strip()]
    return lines[-1] if lines else ""


def links_under(directory, excluded=None):
    for root, directories, files in os.walk(directory):
        for name in directories + files:
            path = os.path.join(root, name)
            if os.path.islink(path):
                yield path
        directories[:] = [name for name in directories if os.path.join(root, name) != excluded]


class Decay:
    """A use's weight halves every half-life."""

    def __init__(self, half_life_days):
        self.half_life = half_life_days * DAY

    def over(self, seconds):
        return 0.5 ** (max(seconds, 0) / self.half_life)


class Ledger:
    """For each used path, its decayed use count as of its last use. It also
    holds the journal cursor that the count has been folded up to."""

    def __init__(self, path, decay):
        self.path = path
        self.decay = decay
        self.cursor = None
        self.uses = {}
        if os.path.exists(path):
            with open(path) as ledger_file:
                self.read(datom.Reader(ledger_file.read()))

    def read(self, reader):
        reader.expect("{")
        self.cursor = reader.option(reader.string)
        reader.expect("[")
        while not reader.closes("]"):
            reader.expect("{")
            path = reader.string()
            score = reader.decimal()
            last = reader.integer()
            reader.expect("}")
            self.uses[path] = (score, last)
        reader.expect("}")

    def credit(self, path, moment):
        score, last = self.uses.get(path, (0.0, moment))
        if moment >= last:
            self.uses[path] = (score * self.decay.over(moment - last) + 1, moment)
        else:
            self.uses[path] = (score + self.decay.over(last - moment), last)

    def score(self, path, now):
        score, last = self.uses.get(path, (0.0, now))
        return score * self.decay.over(now - last)

    def forget_absent(self):
        for path in [path for path in self.uses if not os.path.lexists(path)]:
            del self.uses[path]

    def write(self):
        entries = [
            f"{{ {datom.string(path)} {datom.decimal(score)} {last} }}"
            for path, (score, last) in sorted(self.uses.items())
        ]
        cursor = datom.option(self.cursor, datom.string)
        uses = "[ " + "\n    ".join(entries) + " ]" if entries else "[ ]"
        temporary = self.path + ".next"
        with open(temporary, "w") as ledger_file:
            ledger_file.write(f"{{ {cursor}\n  {uses} }}\n")
        os.replace(temporary, self.path)


class Builds:
    """The builds that the post-build hook has recorded in the journal since
    the ledger's cursor. Each one credits its outputs, its sources and the
    outputs it used of each input derivation."""

    def __init__(self, settings):
        self.settings = settings

    def stored(self, name):
        return os.path.join(self.settings["store"], name)

    def recorded(self, cursor):
        command = [
            self.settings["journalctl"],
            "--identifier", self.settings["useIdentifier"],
            "--output", "json", "--no-pager", "--quiet",
        ]
        if cursor is not None:
            command.append(f"--after-cursor={cursor}")
        builds = []
        for line in run(command).stdout.splitlines():
            entry = json.loads(line)
            builds.append((entry["MESSAGE"], int(entry["__REALTIME_TIMESTAMP"]) // 1_000_000))
            cursor = entry["__CURSOR"]
        return builds, cursor

    def shown(self, paths):
        present = sorted(path for path in paths if os.path.exists(path))
        if not present:
            return {}
        result = run([self.settings["nix"], "derivation", "show", "--stdin"], "\n".join(present))
        if result.returncode != 0:
            report(f"Unshown.{datom.string(last_line(result.stderr))}")
            return {}
        return json.loads(result.stdout)["derivations"]

    def used_by(self, derivation, inputs):
        paths = [output["path"] for output in derivation["outputs"].values() if "path" in output]
        paths += derivation["inputs"]["srcs"]
        for name, used in derivation["inputs"]["drvs"].items():
            outputs = inputs.get(name, {}).get("outputs", {})
            paths += [outputs[output]["path"] for output in used["outputs"] if "path" in outputs.get(output, {})]
        return [self.stored(path) for path in paths]

    def fold(self, ledger):
        builds, cursor = self.recorded(ledger.cursor)
        derivations = self.shown({derivation for derivation, _ in builds})
        inputs = self.shown({
            self.stored(name)
            for derivation in derivations.values()
            for name in derivation["inputs"]["drvs"]
        })
        unknown = 0
        for derivation_path, moment in builds:
            derivation = derivations.get(os.path.basename(derivation_path))
            if derivation is None:
                unknown += 1
                continue
            for path in self.used_by(derivation, inputs):
                ledger.credit(path, moment)
        ledger.cursor = cursor
        report(f"Folded.{{ {len(builds) - unknown} {unknown} }}")


class Links:
    """The links that root store paths. Profiles are found by their shape
    wherever they are: a symlink P that points at a sibling P-N-link. Indirect
    roots and direct roots are found where Nix keeps them."""

    def __init__(self, settings):
        self.settings = settings
        self.indirect = settings["indirectRootDirectory"]
        self.kept_names = set(settings["keptLinkNames"])
        self.kept_targets = {
            os.path.realpath(link) for link in settings["keptGenerationTargets"] if os.path.lexists(link)
        }

    @staticmethod
    def current(profile):
        """The generation a profile points at, or None when the path is not a profile."""
        if not os.path.islink(profile):
            return None
        target = os.readlink(profile)
        if os.path.dirname(target) not in ("", os.path.dirname(profile)):
            return None
        match = GENERATION.match(os.path.basename(target))
        if match is None or match.group(1) != os.path.basename(profile):
            return None
        return int(match.group(2))

    def profile_of(self, link):
        """The profile a link is, or the profile it is a generation of."""
        if self.current(link) is not None:
            return link
        match = GENERATION.match(os.path.basename(link))
        if match is not None:
            profile = os.path.join(os.path.dirname(link), match.group(1))
            if self.current(profile) is not None:
                return profile
        return None

    def indirect_roots(self):
        roots = {}
        for name in os.listdir(self.indirect):
            entry = os.path.join(self.indirect, name)
            if os.path.islink(entry):
                roots[entry] = os.readlink(entry)
        return roots

    def generations(self, profile):
        directory, name = os.path.split(profile)
        found = {}
        for entry in os.listdir(directory):
            match = GENERATION.match(entry)
            if match is not None and match.group(1) == name:
                found[int(match.group(2))] = os.path.join(directory, entry)
        return found

    def prune(self, indirect):
        candidates = list(links_under(self.settings["profileDirectory"])) + list(indirect.values())
        profiles = {profile for profile in map(self.profile_of, candidates) if profile is not None}
        pruned = 0
        for profile in sorted(profiles):
            current = self.current(profile)
            dropped = sorted(
                number
                for number, link in self.generations(profile).items()
                if number != current and os.path.realpath(link) not in self.kept_targets
            )
            if not dropped:
                continue
            result = run([self.settings["nixEnv"], "--profile", profile, "--delete-generations", *map(str, dropped)])
            if result.returncode == 0:
                pruned += len(dropped)
            else:
                report(f"Unpruned.{{ {datom.string(profile)} {datom.string(last_line(result.stderr))} }}")
        return pruned

    def unregister(self, indirect):
        unregistered = 0
        for entry, link in indirect.items():
            if not os.path.lexists(link):
                continue
            if os.path.basename(link) in self.kept_names or self.profile_of(link) is not None:
                continue
            os.unlink(entry)
            unregistered += 1
        return unregistered

    def unknown_direct_roots(self):
        store = self.settings["store"] + "/"
        return [
            link
            for link in links_under(self.settings["rootDirectory"], self.indirect)
            if os.path.basename(link) not in self.kept_names and os.path.realpath(link).startswith(store)
        ]

    def collect(self):
        indirect = self.indirect_roots()
        pruned = self.prune(indirect)
        unregistered = self.unregister(indirect)
        unknown = datom.vector([datom.string(link) for link in self.unknown_direct_roots()])
        report(f"Links.{{ {pruned} {unregistered} {unknown} }}")


class Paths:
    """The dead store paths, ranked by use. A path never ranks below a dead
    path that refers to it, nor a derivation below its output. They are
    deleted least used first until free space reaches High."""

    def __init__(self, settings, ledger, decay):
        self.settings = settings
        self.ledger = ledger
        self.decay = decay

    def stored(self, name):
        return os.path.join(self.settings["store"], name)

    def dead(self):
        result = run([self.settings["nixStore"], "--gc", "--print-dead"])
        if result.returncode != 0:
            report(f"Unlisted.{datom.string(last_line(result.stderr))}")
        prefix = self.settings["store"] + "/"
        return [line for line in result.stdout.splitlines() if line.startswith(prefix)]

    def described(self, paths):
        if not paths:
            return {}
        result = run(
            [self.settings["nix"], "path-info", "--json", "--json-format", "2", "--stdin"],
            "\n".join(paths),
        )
        info = json.loads(result.stdout)["info"]
        return {self.stored(name): described for name, described in info.items() if described is not None}

    def ranked(self, described, now):
        """Least used first. A path comes after every dead path that Nix
        deletes only with it or before it: each path that refers to it and,
        for a derivation, each output it built. So any first part of the
        order can be deleted alone."""
        effective = {
            path: self.ledger.score(path, now) + self.decay.over(now - info["registrationTime"])
            for path, info in described.items()
        }
        followers = {path: set() for path in described}
        for path, info in described.items():
            for reference in map(self.stored, info["references"]):
                if reference in described and reference != path:
                    followers[path].add(reference)
            deriver = info.get("deriver")
            if deriver is not None and self.stored(deriver) in described:
                followers[path].add(self.stored(deriver))
        waiting = dict.fromkeys(described, 0)
        for following in followers.values():
            for follower in following:
                waiting[follower] += 1
        ready = [path for path, count in waiting.items() if count == 0]
        place = {}
        while ready:
            path = ready.pop()
            place[path] = len(place)
            for follower in followers[path]:
                effective[follower] = max(effective[follower], effective[path])
                waiting[follower] -= 1
                if waiting[follower] == 0:
                    ready.append(follower)
        return sorted(described, key=lambda path: (effective[path], place.get(path, len(described))))

    def collect(self, high):
        store = self.settings["store"]
        described = self.described(self.dead())
        order = self.ranked(described, time.time())
        position = 0
        while True:
            free = free_bytes(store)
            if free >= high:
                report(f"Reached.{{ {free} {high} }}")
                return
            batch = []
            size = 0
            while position < len(order) and size < high - free:
                path = order[position]
                position += 1
                if os.path.lexists(path):
                    batch.append(path)
                    size += described[path]["narSize"]
            if not batch:
                report(f"Short.{{ {free} {high} }}")
                return
            result = run([self.settings["nix"], "store", "delete", "--stdin"], "\n".join(batch))
            if result.returncode != 0:
                report(f"Undeleted.{datom.string(last_line(result.stderr))}")
            report(f"Deleted.{{ {len(batch)} {free_bytes(store) - free} }}")


def main(settings_path):
    with open(settings_path) as settings_file:
        settings = json.load(settings_file)
    if free_bytes(settings["store"]) >= settings["low"] * GIBIBYTE:
        return
    decay = Decay(settings["halfLifeDays"])
    ledger = Ledger(os.path.join(os.environ["STATE_DIRECTORY"], settings["ledgerFile"]), decay)
    Builds(settings).fold(ledger)
    ledger.write()
    Links(settings).collect()
    Paths(settings, ledger, decay).collect(int(settings["high"] * GIBIBYTE))
    ledger.forget_absent()
    ledger.write()


if __name__ == "__main__":
    main(sys.argv[1])
