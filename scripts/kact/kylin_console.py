"""Start the offline job on a fresh Kylin live desktop without an SSH service."""
import json
from pathlib import Path
import socket
import sys
import time


class Console:
    def __init__(self, vm):
        self.vm = vm
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(30)
        self.sock.connect(str(vm / "qmp.sock"))
        self.stream = self.sock.makefile("rb")
        if "QMP" not in json.loads(self.stream.readline()):
            raise RuntimeError("Not a QMP console")
        self.request("qmp_capabilities")

    def request(self, command, **options):
        payload = dict(execute=command, arguments=options)
        self.sock.sendall((json.dumps(payload) + "\n").encode())
        while True:
            message = json.loads(self.stream.readline())
            if "error" in message:
                raise RuntimeError(message["error"])
            if "return" in message:
                return message["return"]

    def key(self, *codes):
        keys = [dict(type="qcode", data=code) for code in codes]
        self.request("send-key", keys=keys, **{"hold-time": 40})
        time.sleep(.1)

    def type(self, command):
        special = {" ": "spc", "/": "slash", "-": "minus", ".": "dot", "\n": "ret",
                   "&": "shift-7", ">": "shift-dot", ";": "semicolon"}
        for ch in command:
            if ch.isupper():
                self.key("shift", ch.lower())
            else:
                self.key(*special.get(ch, ch).split("-"))

    def wait_screen(self, terminal):
        # This ISO's UKUI desktop has a blue sky, a dark panel and a white
        # terminal. Do not type at a boot menu, installer or login screen.
        target = self.vm.parent / "screen.ppm"
        for _ in range(100):
            self.request("screendump", filename=str(target))
            with target.open("rb") as screen:
                if screen.readline() != b"P6\n":
                    raise ValueError("Expected QEMU PPM screenshot")
                w, h = map(int, screen.readline().split())
                screen.readline()
                pixels = screen.read()
            def rgb(x, y):
                i = 3 * (int(y*h)*w + int(x*w))
                return pixels[i:i+3]
            r, g, b = rgb(.90, .08)
            desktop = b > g + 30 and g > r + 30 and max(rgb(.5, .97)) < 60
            white = sum(min(rgb(x/100, y/100)) > 235
                        for x in range(10, 50, 4) for y in range(22, 52, 3))
            if desktop and (white > 70 if terminal else white < 10):
                return
            time.sleep(6)
        raise TimeoutError(f"Check the Kylin console at {target}")

    def build(self):
        self.wait_screen(False)
        time.sleep(10)
        self.key("ctrl", "alt", "t")
        self.wait_screen(True)
        self.type(" udisksctl mount -b /dev/vda2\n")
        time.sleep(5)
        self.type(" cd /media/kylin/ASTERBUILD && bash start.sh > run.log 2>&1; sync; systemctl poweroff\n")
        print("Kylin build started. Waiting for guest shutdown.", flush=True)
        self.stream.close()
        self.sock.close()
        for _ in range(720):
            if not (self.vm / "qmp.sock").exists():
                return
            time.sleep(10)
        raise TimeoutError("Guest still running. Check the VM before collecting results.")


if __name__ == "__main__":
    root, iso = (Path(item).resolve(strict=True) for item in sys.argv[1:])
    vm = root / "krun-amd64"
    if (vm / "seed.iso").resolve() != iso:
        sys.exit("Unexpected Kylin VM media")
    Console(vm).build()
