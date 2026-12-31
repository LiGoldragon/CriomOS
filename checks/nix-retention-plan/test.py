import json
import runpy
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

program, builder, other = sys.argv[1:]
api = runpy.run_path(program)
builder, other = (json.loads(Path(p).read_text()) for p in (builder, other))
gib = 1024 ** 3

with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    store = root / "store"
    store.mkdir()
    for name in ("live", "boot", "rollback", "link-root"):
        (store / name).mkdir()
    profiles = root / "profiles"
    profiles.mkdir()
    (profiles / "system").symlink_to(store / "live")
    (profiles / "system-2-link").symlink_to(store / "rollback")
    automatic = root / "automatic"
    automatic.mkdir()
    (root / "outside").symlink_to(store / "link-root")
    (automatic / "link").symlink_to(root / "outside")
    (automatic / "stale").symlink_to(root / "absent")
    before = {p.name: p.readlink() for p in automatic.iterdir()}
    unreadable = set()
    profile = api["root_tree"](profiles, store, unreadable)
    registered = api["root_tree"](automatic, store, unreadable)
    assert not unreadable
    with patch.object(Path, "iterdir", side_effect=PermissionError):
        assert api["root_tree"](profiles, store, unreadable) == {}
    assert unreadable == {str(profiles)}
    boot, next_boot = api["boot_roots"]([
        {
            "type": "type1", "id": "next", "isDefault": True,
            "options": f"quiet init={store / 'boot' / 'init'} resume=unchanged",
        }
    ], store)
    assert next_boot == [str(store / "boot")]
    assert profile[str(profiles / "system-2-link")] == str(store / "rollback")
    assert {p.name: p.readlink() for p in automatic.iterdir()} == before
    observed = set(profile.values()) | set(boot.values()) | set(registered.values())

    def path(s): return str(store / s)

    fixture = {
        "registered": {path(n): {"references": []} for n in [
            "live", "boot", "rollback", "link-root", "lib", "compiler.drv",
            "offline-runtime", "offline-temp", "spare", "unneeded-output",
        ]},
        "protected": [path("offline-runtime"), path("offline-temp")],
    }
    fixture["registered"][path("live")] = {"references": [path("lib")], "deriver": path("compiler.drv")}
    fixture["registered"][path("unneeded-output")]["deriver"] = path("compiler.drv")
    for policy in (builder, other):
        plan = api["plan"]
        absent = plan(policy | {"headroom": None}, 0, observed)
        assert absent["state"] == "no-headroom-declared" and absent["wouldDelete"] == []
        enough = plan(policy, 2 * gib, observed)
        assert enough["state"] == "at-or-above-low" and enough["wouldDelete"] == []
        unmeasured = plan(policy, gib, observed)
        assert unmeasured["state"] == "below-low-no-offline-inventory" and unmeasured["wouldDelete"] == []
        blocked = plan(policy, gib, observed, fixture, unreadable)
        assert blocked["state"] == "below-low-incomplete-roots" and blocked["wouldDelete"] == []
        review = plan(policy, gib, observed, fixture)
        assert review["wouldDelete"] == []
        assert observed <= set(review["protectedClosure"])
        assert set(fixture["protected"]) <= set(review["protectedClosure"])
        assert path("lib") in review["protectedClosure"]
        assert (path("compiler.drv") in review["protectedClosure"]) == policy["keepDerivations"]
        assert {path("unneeded-output"), path("spare")} <= set(review["candidates"])
    print("PASS configured role, absent/high headroom, live/boot/rollback closures, stale link preservation")
