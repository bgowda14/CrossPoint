"""Runs a live test and says so when the Mac slept meanwhile (lid closed): its waiting times mean nothing then.
  python3 scripts/live/awake.py bash scripts/test-live-switch.sh --live"""
import subprocess, sys, time
wall, awake = time.time(), time.monotonic()   # monotonic stands still while the Mac sleeps
code = subprocess.run(["caffeinate", "-i"] + sys.argv[1:]).returncode
slept = (time.time() - wall) - (time.monotonic() - awake)
if slept > 5: print(f"NOT VALID: the Mac slept for {slept:.0f} s during this test. Keep the lid open and run it again."); sys.exit(3)
sys.exit(code)
