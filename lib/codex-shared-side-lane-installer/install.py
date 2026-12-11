"""Apply or retract one immutable shared side-lane plan; never start it."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import pwd
import socket
import stat
import subprocess
import sys
import tempfile
import tomllib


class Refusal(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Refusal(message)


def file_stat(path):
    try:
        return path.lstat()
    except FileNotFoundError:
        return None


def owned_directory(path):
    information = file_stat(path)
    require(
        information and stat.S_ISDIR(information.st_mode) and information.st_uid == os.getuid(),
        f"not an owned directory: {path}",
    )


def validate_user(target):
    uid = os.getuid()
    user = pwd.getpwuid(uid)
    require(
        (socket.gethostname(), uid, os.geteuid(), user.pw_name, user.pw_dir)
        == (target["node"], target["uid"], target["uid"], target["user"], target["home"]),
        "local host/login does not match the authorization",
    )


class UserManager:
    def __init__(self, systemctl, target, unit):
        bus = Path(target["userManagerBus"])
        info = bus.lstat()
        require(stat.S_ISSOCK(info.st_mode) and info.st_uid == target["uid"], "not the authorized user bus")
        self.command = [systemctl, "--user", "--no-pager"]
        self.environment = {
            "HOME": target["home"],
            "XDG_RUNTIME_DIR": str(bus.parent),
            "DBUS_SESSION_BUS_ADDRESS": f"unix:path={bus}",
        }
        self.unit = unit

    def state(self):
        fields = ("LoadState", "ActiveState", "MainPID", "UnitFileState", "FragmentPath", "NeedDaemonReload")
        result = subprocess.run(
            [*self.command, "show", "--property=" + ",".join(fields), "--", self.unit],
            env=self.environment, capture_output=True, text=True, check=False,
        )
        state = dict(line.split("=", 1) for line in result.stdout.splitlines())
        require(
            (result.returncode == 0 or state.get("LoadState") == "not-found")
            and all(field in state for field in fields[:3]),
            "could not read candidate unit state: " + result.stderr.strip(),
        )
        require(state["ActiveState"] == "inactive" and state["MainPID"] == "0", "candidate unit is not inactive")
        require(state.get("UnitFileState", "") in ("", "disabled", "linked", "not-found"),
                "candidate unit has user-manager enablement or a preset link")
        return state

    def reload(self):
        subprocess.run([*self.command, "daemon-reload"], env=self.environment, check=True)
        return self.state()


def fingerprint(path):
    information = file_stat(path)
    if information is None:
        return None
    identity = [information.st_dev, information.st_ino, information.st_mode, information.st_uid]
    if stat.S_ISDIR(information.st_mode):
        return identity
    if stat.S_ISLNK(information.st_mode):
        return [*identity, information.st_mtime_ns, os.readlink(path)]
    if stat.S_ISREG(information.st_mode):
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as source:
            current = os.fstat(source.fileno())
            require(stat.S_ISREG(current.st_mode) and current.st_ino == information.st_ino,
                    f"changed while reading: {path}")
            return [*identity, information.st_mtime_ns, hashlib.file_digest(source, "sha256").hexdigest()]
    return [*identity, information.st_mtime_ns]


def tree(path, expected=None):
    """Record new Hexis state, or compare exactly those entries on removal."""
    root = fingerprint(path)
    if root is None:
        return {}
    if expected is not None and root != expected.get("."):
        return None
    values = {".": root}
    if stat.S_ISDIR(root[2]):
        pending = [path]
        while pending:
            for entry in pending.pop().iterdir():
                name = str(entry.relative_to(path))
                if expected is not None and name not in expected:
                    return None  # Do not read new files.
                information = fingerprint(entry)
                if expected is not None and information != expected[name]:
                    return None
                values[name] = information
                if information and stat.S_ISDIR(information[2]):
                    pending.append(entry)
    return values


def write_receipt(path, receipt):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as output:
        temporary = Path(output.name)
        try:
            json.dump(receipt, output)
            output.flush()
            os.fsync(output.fileno())
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


class Installation:
    def __init__(self, share, grant, plan, manager):
        self.binding = grant["bundle"]["planSha256"]
        self.home = Path(plan["homeDirectory"])
        self.private = Path(plan["privateDirectory"])
        self.configuration = Path(plan["config"]["path"])
        self.hexis_home = Path(plan["config"]["applyHome"])
        self.config_plan = plan["config"]
        self.unit = Path(plan["unit"]["target"])
        self.unit_source = Path(plan["unit"]["source"])
        self.receipt = self.private / grant["receiptName"]
        self.absent = [Path(path) for path in plan["requiresAbsent"]]
        self.unit_directory = Path(plan["requiresDirectory"])
        self.manager = manager
        require(self.home == Path(grant["target"]["home"]), "plan home does not match the authorization")
        require(
            self.private.parent == self.home
            and self.configuration.parent == self.hexis_home.parent == self.receipt.parent == self.private
            and self.unit.parent == self.unit_directory
            and self.home in self.unit_directory.parents
            and self.unit.name == plan["unit"]["name"],
            "plan targets are not scoped to the authorized home",
        )
        require(
            self.absent == [self.configuration, self.hexis_home, self.unit]
            and plan["add"] == ["createConfig", "linkUnit", "reloadUserManager"]
            and plan["remove"] == ["unlinkUnit", "removeUnchangedConfig", "removeUnchangedHexisState",
                                   "removePrivateDirectoryIfCreatedAndEmpty", "reloadUserManager"],
            "unrecognized plan",
        )
        for path in [self.unit_directory, *self.unit_directory.parents]:
            owned_directory(path)
            if path == self.home:
                break
        if file_stat(self.private) is not None:
            owned_directory(self.private)
        require((share / "bundle" / "unit" / self.unit.name).resolve(strict=True) == self.unit_source
                and self.unit_source.is_file(), "unit is absent from the authorized bundle")
        for name in ("hexis", "declared"):
            require(Path(self.config_plan[name]).is_file(), f"bundle artifact absent: {name}")
        for path in plan["clients"].values():
            require(Path(path).is_file(), "bundle client absent")

    def add(self):
        for path in [*self.absent, self.receipt]:
            require(file_stat(path) is None, f"refusing to replace {path}")
        require(self.manager.state()["LoadState"] == "not-found", "candidate unit already exists in the manager")
        created = file_stat(self.private) is None
        if created:
            self.private.mkdir(mode=0o700)
        receipt = {"plan": self.binding, "private": fingerprint(self.private) if created else None}
        write_receipt(self.receipt, receipt)
        try:
            self.hexis_home.mkdir(mode=0o700)
            try:
                subprocess.run(
                    [self.config_plan["hexis"], "apply", "--file", str(self.configuration),
                     "--declared", self.config_plan["declared"]],
                    env={"HOME": str(self.hexis_home)}, check=True,
                )
            finally:
                receipt.update(config=fingerprint(self.configuration), hexis=tree(self.hexis_home))
                write_receipt(self.receipt, receipt)
            with self.configuration.open("rb") as source:
                require(tomllib.load(source)["features"]["apps"] is False, "Hexis did not apply apps=false")
            self.unit.symlink_to(self.unit_source)
            receipt["unit"] = fingerprint(self.unit)
            write_receipt(self.receipt, receipt)
            state = self.manager.reload()
            require(
                state["LoadState"] == "loaded" and state.get("FragmentPath") == str(self.unit)
                and state.get("NeedDaemonReload") == "no",
                "reloaded manager did not load the exact inactive unit link",
            )
        except (OSError, subprocess.SubprocessError, Refusal, ValueError, KeyError):
            self.retract(receipt)
            raise

    def remove(self):
        info = file_stat(self.receipt)
        require(info and stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()
                and stat.S_IMODE(info.st_mode) == 0o600, "no owned receipt for this installation")
        receipt = json.loads(self.receipt.read_bytes())
        require(receipt["plan"] == self.binding, "receipt belongs to another plan")
        self.retract(receipt)

    def retract(self, receipt):
        self.manager.state()
        for name, path in [("unit", self.unit), ("config", self.configuration)]:
            if file_stat(path) is None:
                continue
            if name in receipt and fingerprint(path) == receipt[name]:
                path.unlink()
            else:
                print(f"preserving changed or unrecorded {path}", file=sys.stderr)
        if file_stat(self.hexis_home) is not None:
            expected = receipt.get("hexis")
            if expected and tree(self.hexis_home, expected) == expected:
                for name in sorted(expected, key=lambda entry: (len(Path(entry).parts), entry), reverse=True):
                    path = self.hexis_home / name
                    if stat.S_ISDIR(expected[name][2]):
                        path.rmdir()
                    else:
                        path.unlink()
            else:
                print(f"preserving changed or unrecorded {self.hexis_home}", file=sys.stderr)
        state = self.manager.reload()
        if file_stat(self.unit) is None:
            require(state["LoadState"] == "not-found", "candidate still resolves after reload")
        self.receipt.unlink()
        if receipt.get("private") and fingerprint(self.private) == receipt["private"]:
            if not any(self.private.iterdir()):
                self.private.rmdir()


def main(share, systemctl, action):
    grant = json.loads((share / "authorization.json").read_bytes())
    require(action in grant["actions"], "action not authorized")
    validate_user(grant["target"])
    bundle = share / "bundle"
    require(bundle.resolve(strict=True) == Path(grant["bundle"]["path"]), "authorized bundle absent")
    plan_bytes = (bundle / "plan.json").read_bytes()
    require(hashlib.sha256(plan_bytes).hexdigest() == grant["bundle"]["planSha256"], "wrong add/remove plan")
    plan = json.loads(plan_bytes)
    manager = UserManager(systemctl, grant["target"], plan["unit"]["name"])
    installation = Installation(share, grant, plan, manager)
    directory = os.open(installation.unit_directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        if action == "add":
            installation.add()
        elif action == "remove":
            installation.remove()
        else:
            raise Refusal("unknown action")
    finally:
        os.close(directory)


if __name__ == "__main__":
    try:
        os.umask(0o077)
        require(len(sys.argv) == 4, "usage: codex-shared-side-lane-install {add|remove}")
        main(Path(sys.argv[1]), sys.argv[2], sys.argv[3])
    except (Refusal, OSError, subprocess.SubprocessError, ValueError, KeyError) as error:
        print(f"side-lane installer: {error}", file=sys.stderr)
        sys.exit(1)
