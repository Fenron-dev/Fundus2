"""Check only public Pub dependencies in the workspace lockfile against OSV."""
import json
from pathlib import Path
import re
import sys
import time
from urllib.request import Request, urlopen


def public_packages(text):
    blocks = re.split(r"(?m)^  (?=[a-zA-Z0-9_]+:$)", text)[1:]
    result = []
    for block in blocks:
        if "    source: hosted" not in block:
            continue
        if not re.search(r'(?m)^      url: "?https://pub.dev"?$', block):
            raise ValueError("Unexpected hosted registry. Review it separately.")
        name = re.search(r"(?m)^      name: ([a-zA-Z0-9_]+)$", block)
        version = re.search(r'(?m)^    version: "?([a-zA-Z0-9.+-]+)"?$', block)
        if not name or not version:
            raise ValueError("Incomplete package in lockfile")
        result.append({"package": {"ecosystem": "Pub", "name": name[1]}, "version": version[1]})
    if not result or len(result) != text.count("    source: hosted"):
        raise ValueError("Incomplete dependency inventory")
    return result


def check(queries):
    req = Request("https://api.osv.dev/v1/querybatch",
                  data=json.dumps({"queries": queries}).encode(),
                  headers={"Content-Type": "application/json"})
    for attempt in range(3):
        try:
            with urlopen(req, timeout=30) as response:
                results = json.load(response)["results"]
            break
        except OSError:
            if attempt == 2:
                raise
            time.sleep(2 ** attempt)
    if len(results) != len(queries):
        raise ValueError("Incomplete advisory response")
    found = False
    for package, result in zip(queries, results):
        for advisory in result.get("vulns", []):
            found = True
            print(package["package"]["name"], package["version"], advisory["id"])
    return found


if __name__ == "__main__":
    packages = public_packages(Path("pubspec.lock").read_text())
    print(f"{len(packages)} public Pub dependencies")
    if "--inventory-only" not in sys.argv:
        sys.exit(1 if check(packages) else 0)
