#!/usr/bin/env python3
"""Copy tcc-node-status, tcc-dashboard, tcc-reward, tcc-nodeguard(-run) and tcc-autoupdate into install-node.sh between their heredoc
markers. Run after editing either tool:  python3 embed-tools.py"""
import pathlib
import re

d = pathlib.Path(__file__).resolve().parent
inst = (d / "install-node.sh").read_text()
for src, marker in (("tcc-node-status", "TCC_STATUS_EOF"), ("tcc-dashboard", "TCC_DASHBOARD_EOF"), ("tcc-reward", "TCC_REWARD_EOF"),
                    ("tcc-nodeguard", "TCC_GUARD_EOF"), ("tcc-nodeguard-run", "TCC_GUARDRUN_EOF"), ("tcc-autoupdate", "TCC_AUTOUPDATE_EOF")):
    body = (d / src).read_text()
    assert marker not in body, f"{src} contains its own heredoc marker"
    if not body.endswith("\n"):
        body += "\n"
    pat = re.compile(r"(<<'%s'\n).*?(^%s$)" % (marker, marker), re.S | re.M)
    assert len(pat.findall(inst)) == 1, f"marker {marker} not found exactly once"
    inst = pat.sub(lambda m: m.group(1) + body + m.group(2), inst)
(d / "install-node.sh").write_text(inst)
print("embedded the tools into install-node.sh")
