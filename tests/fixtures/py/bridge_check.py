"""Used by the end-to-end tests: loads the scale_in_place bridge with the
backend named on the command line (native or ctypes) and prints what the
calls did to their arguments."""
import array
import importlib.util
import json
import os
import sys

os.environ["ZIG_ANYTHING_BRIDGE"] = sys.argv[1] if len(sys.argv) > 1 else ""
here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("port", os.path.join(here, "..", "zig-port", "scale_in_place", "bridge", "port.py"))
port = importlib.util.module_from_spec(spec)
spec.loader.exec_module(port)
xs = [1.0, 2.0, 3.0]
n = port.scale_in_place(xs, 2.0)
ys = [5.0]
port.scale_in_place_batch([[ys, 3.0]])
buffer = None
if port.backend == "native":
    # A writable buffer of doubles is passed without copying: the port
    # writes straight into it.
    buf = array.array("d", [1.0, 2.0, 3.0])
    port.scale_in_place(buf, 2.0)
    buffer = list(buf)
try:
    port.scale_in_place("not a list", 2.0)
    bad = "no error"
except Exception as e:  # noqa: BLE001
    bad = type(e).__name__
print(json.dumps({"backend": port.backend, "n": n, "xs": xs, "ys": ys, "floats": all(type(x) is float for x in xs + ys), "buffer": buffer, "badArg": bad}))
