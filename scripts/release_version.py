"""Use the locked workspace as the single source for installer versions."""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def version():
    metadata = json.loads(subprocess.check_output(
        ["cargo", "metadata", "--locked", "--no-deps", "--format-version", "1"], cwd=ROOT))
    name, = [p["version"] for p in metadata["packages"] if p["name"] == "etch-desktop"]
    build = metadata["metadata"]["distribution"]["build"]
    if not re.fullmatch(r"\d+\.\d+\.\d+(?:-rc\.\d+)?", name) or not isinstance(build, int) or build < 214:
        raise ValueError("Check workspace version and distribution build number")
    return name, build


if __name__ == "__main__":
    name, build = version()
    if sys.argv[1:] == ["--debian"]:
        print(name.replace("-rc.", "~rc"))
    else:
        print(json.dumps(dict(version=name, build=build)))
