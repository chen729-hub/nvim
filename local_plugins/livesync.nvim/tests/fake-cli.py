"""No-network fixture for the Neovim process host contract, not a sync engine."""
import base64
import json
import pathlib
import signal
import sys
import time

args = sys.argv[1:]
db = pathlib.Path(args[0])
settings = json.loads(pathlib.Path(args[args.index("--settings") + 1]).read_text())
vault = args[args.index("--vault") + 1]
command_index = args.index("--vault") + 2
command = args[command_index]
assert command in ("daemon", "info")
db.joinpath("test-argv.json").write_text(json.dumps(args))
if settings.get("fixture_fail"):
    print("fixture process failed", flush=True)
    sys.exit(7)

secret = settings["couchDB_PASSWORD"]
sys.stdout.write("split secret=" + secret[:4])
sys.stdout.flush()
time.sleep(0.04)
print(secret[4:], flush=True)
print("passphrase=" + settings["passphrase"], flush=True)
print("url=https://fixture:" + secret + "@example.invalid/database", flush=True)
auth = base64.b64encode((settings["couchDB_USER"] + ":" + secret).encode()).decode()
print("Authorization: Basic " + auth, flush=True)
print("Authorization: Bearer fixture-token-not-in-settings", flush=True)
print("ready", flush=True)

if command == "info":
    print("metadata for " + args[command_index + 1], flush=True)
    sys.exit(0)

running = True


def stop(_signal, _frame):
    global running
    running = False


signal.signal(signal.SIGINT, stop)
signal.signal(signal.SIGTERM, stop)
while running:
    time.sleep(0.02)
print("stopped", flush=True)
