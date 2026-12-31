"""Build a read-only retention report; never call Nix or change a GC root."""
import argparse
import json
import os
import shlex
import socket
import stat
import subprocess
from pathlib import Path


def store_path(store, name):
    """Read only the first store component, even for init or a profile link."""
    path = Path(name)
    try:
        parts = path.relative_to(store).parts
    except ValueError:
        return None
    return str(store / parts[0]) if parts else None


def link(path, store):
    if path.is_symlink():
        return store_path(store, path.resolve())
    return None


def root_tree(directory, store, unreadable):
    """Follow links as roots, not as directories to traverse."""
    roots = {}
    todo = [Path(directory)]
    while todo:
        path = todo.pop()
        try:
            mode = path.lstat().st_mode
            if stat.S_ISDIR(mode):
                todo.extend(path.iterdir())
            elif stat.S_ISLNK(mode):
                target = link(path, store)
                if target is not None:
                    roots[str(path)] = target
            elif stat.S_ISREG(mode):
                candidate = store / path.name
                if candidate.exists():
                    roots[str(path)] = str(candidate)
        except FileNotFoundError:
            continue
        except PermissionError:
            unreadable.add(str(path))
    return roots


def boot_roots(entries, store):
    roots, default = {}, []
    for entry in entries:
        # systemd-boot type-1 entries name the NixOS system as init=PATH/init.
        if entry.get("type") != "type1":
            continue
        for option in shlex.split(entry.get("options") or ""):
            if option.startswith("init="):
                target = store_path(store, option.removeprefix("init="))
                if target:
                    roots[entry["id"]] = target
                    if entry.get("isDefault"):
                        default.append(target)
    return roots, default


def review_unrooted(policy, snapshot, observed):
    # Snapshot keys are registered paths. The caller also supplies runtime and
    # temporary roots as of that same offline snapshot. Preserve the union
    # with the observed live, boot, profile and registered roots.
    registered = snapshot["registered"]
    keep, pending = set(), list(set(snapshot["protected"]) | observed)
    while pending:
        path = pending.pop()
        if path in keep:
            continue
        if path not in registered:
            raise ValueError("the snapshot does not contain a protected path or its dependency")
        keep.add(path)
        entry = registered[path]
        pending.extend(ref for ref in entry["references"] if ref not in keep)
        if policy["keepDerivations"] and entry.get("deriver") in registered:
            pending.append(entry["deriver"])
    return sorted(keep), sorted(registered.keys() - keep)


def plan(policy, free, protected, snapshot=None, unreadable=()):
    headroom = policy["headroom"]
    answer = {
        "headroom": headroom,
        "freeBytes": free,
        "role": policy["role"],
        "keepDerivations": policy["keepDerivations"],
        "keepOutputs": policy["keepOutputs"],
        "wouldDelete": [],
    }
    if headroom is None:
        return answer | {"state": "no-headroom-declared", "wouldKeep": "all registered paths"}
    if free >= headroom["low"] * (1024 ** 3):
        return answer | {"state": "at-or-above-low", "wouldKeep": "all registered paths"}
    if unreadable:
        return answer | {"state": "below-low-incomplete-roots", "wouldKeep": "all paths: root inventory incomplete"}
    if snapshot is None:
        return answer | {"state": "below-low-no-offline-inventory", "wouldKeep": "all paths: no reviewed list"}
    kept, candidates = review_unrooted(policy, snapshot, protected)
    # This is not an ordered deletion list. NAR sizes do not predict actual
    # disk reclaimed up to the high watermark, especially for hard links.
    return answer | {"state": "below-low-offline-review", "protectedClosure": kept, "candidates": candidates}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("policy", type=Path, help="projected system.build.nixRetentionPolicy")
    parser.add_argument("--offline-inventory", type=Path, help="registered references and protected runtime roots from an offline snapshot")
    args = parser.parse_args()
    policy = json.loads(args.policy.read_text())
    host = socket.gethostname().split(".")[0]
    if policy["host"] != host:
        parser.error("the projected policy names a different host")
    store = Path(policy["storeDirectory"])
    stats = os.statvfs(store)
    links = {p: link(Path(p), store) for p in policy["systemLinks"]}
    unreadable = set()
    profiles = root_tree(policy["profileDirectory"], store, unreadable)
    registered_roots = root_tree(policy["rootDirectory"], store, unreadable)
    entries = subprocess.run(policy["bootEntriesCommand"], check=True, capture_output=True, text=True)
    boot, default = boot_roots(json.loads(entries.stdout), store)
    observed = set(links.values()) | set(profiles.values()) | set(boot.values()) | set(registered_roots.values())
    observed.discard(None)
    snapshot = json.loads(args.offline_inventory.read_text()) if args.offline_inventory else None
    report = plan(policy, stats.f_bavail * stats.f_frsize, observed, snapshot, unreadable)
    print(json.dumps(report | {
        "host": host,
        "systemLinks": links,
        "bootDefault": default,
        "bootEntries": boot,
        "profileRoots": profiles,
        "registeredRoots": sorted(set(registered_roots.values())),
        "unreadableRootLocations": sorted(unreadable),
    }, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
