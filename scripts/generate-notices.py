#!/usr/bin/env python3
"""Writes THIRD_PARTY_NOTICES.md from the crates that end up in the app, plus vendored code."""
import json, pathlib, subprocess

root = pathlib.Path(__file__).resolve().parent.parent
meta = json.loads(subprocess.check_output(
    ["cargo", "metadata", "--format-version=1", "--locked", "--filter-platform", "aarch64-apple-darwin"], cwd=root / "core"))
tree = subprocess.check_output(
    ["cargo", "tree", "--locked", "-e", "normal", "--prefix", "none", "-f", "{p}", "-p", "tsjoen-ffi", "-p", "tsjoen-engine-app"],
    cwd=root / "core", text=True)
shipped = {tuple(line.split()[:2]) for line in tree.splitlines() if line.strip()}
out = ["# Third-party notices", "", "Tsjoen DJ is MIT-licensed and includes the software below. Thank you to everyone who made it.", ""]

def add(name, license, url, texts):
    out.extend([f"## {name}", "", f"License: {license}" + (f"  \nSource: {url}" if url else ""), ""])
    for text in texts:
        out.extend(["```", text.strip().replace("```", "'''"), "```", ""])

vendor = root / "core/crates/tsjoen-dsp/vendor"
for name in ["signalsmith-stretch", "signalsmith-linear"]:
    add(name, "MIT", "https://github.com/Signalsmith-Audio/" + name.replace("signalsmith-linear", "linear"), [(vendor / name / "LICENSE.txt").read_text()])
for p in sorted(meta["packages"], key=lambda p: p["name"]):
    if not p["source"] or (p["name"], "v" + p["version"]) not in shipped:
        continue
    folder = pathlib.Path(p["manifest_path"]).parent
    files = sorted(f for f in folder.iterdir() if f.is_file() and f.name.upper().startswith(("LICENSE", "LICENCE", "COPYING", "NOTICE")))
    # With a choice of licenses, MIT is the one used.
    mit = [f for f in files if "MIT" in f.name.upper()]
    add(f'{p["name"]} {p["version"]}', p["license"] or "see text", p["repository"], [f.read_text(errors="replace") for f in (mit or files)])
(root / "THIRD_PARTY_NOTICES.md").write_text("\n".join(out))
print(f"Wrote THIRD_PARTY_NOTICES.md ({len(out)} lines)")
