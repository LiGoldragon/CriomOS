import json
from pathlib import Path
import subprocess
import sys
import time

sleep, report, amount, gate = sys.argv[1:]
companion = subprocess.Popen([sleep, "infinity"])
path = Path(report)
path.write_text(json.dumps({"path": Path("/proc/self/cgroup").read_text().strip(),
                            "companion": companion.pid}) + "\n")
if gate != "-":
    while not Path(gate).is_file():
        time.sleep(0.05)
held = []
for _ in range(int(amount)):
    held.append(bytearray(b"\x01") * (1 << 20))
path.with_suffix(".ready").touch()
while True:
    time.sleep(1)
