#!/usr/bin/env python3
"""Turns on sharing for a live test's own throwaway project. A person agrees in a macOS dialog, which an unattended test has nobody to
click; the dialog itself is tested by hand. Works only on a test's records under ~/crosspoint-sandbox, never on ~/.crosspoint."""
import json, os, sys
box = os.path.realpath(os.path.expanduser("~/crosspoint-sandbox")) + "/"
state = os.path.realpath(sys.argv[1])
if not state.startswith(box + ".state-"): sys.exit("Refusing: not a test's own records")
f = state + "/config.json"; c = json.load(open(f))
for p in c["projects"]:
    if not os.path.realpath(p["path"]).startswith(box): sys.exit("Refusing: not a test project")
    p["shareWith"] = ["codex"]
json.dump(c, open(f, "w"))
