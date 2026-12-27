"""Tests the helper against the fake camera: python3 test/run.py <lightkiln_camera> [part of a test name]

On Linux with wine this also runs lightkiln_camera_fake.exe, the Windows build."""

import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

EXE = [os.path.abspath(sys.argv[1])]
if EXE[0].endswith(".exe") and os.name != "nt":
    EXE.insert(0, "wine")
BRANDS = {
    "panasonic": "usb:04da,2382",
    "canon": "usb:04a9,32f8",
    "nikon": "usb:04b0,044c",
    "sony": "usb:054c,0da7",
    "fuji": "usb:04cb,02dc",
}
SHUTTER = {"panasonic": "9404", "canon": "9128 2", "nikon": "9207", "sony": "9207 d2c2 <02", "fuji": "1016 d208 <0403"}
# Releases a photo that is only in the camera's memory, once it is saved.
RELEASE = {"canon": "9117", "nikon": "90c3", "fuji": "100b"}
# Delete, write to the card, format, reset, power off, set the clock.
NEVER = ["100b", "100c", "100d", "100f", "1010", "1012", "1013", "1017", "1019", "101a", "9406", "940d", "9606", "9607", "1016 5011"]


class Camera:
    def __init__(self, brand, files="JPG,RAW", port=None, before=lambda folder: None, **settings):
        self.brand = brand
        self.in_memory = settings.get("memory", brand == "fuji")
        self.dir = pathlib.Path(tempfile.mkdtemp(prefix="fake_camera_"))
        self.inbox = self.dir / "inbox"
        self.inbox.mkdir()
        before(self.inbox)
        env = {**os.environ, "FAKE_DIR": str(self.dir), "FAKE_BRAND": brand, "FAKE_FILES": files}
        env.update({f"FAKE_{key.upper()}": str(value) for key, value in settings.items()})
        self.output = open(self.dir / "output", "w")
        self.process = subprocess.Popen(
            [*EXE, "--port", port or BRANDS[brand], "--capture-tethered", "--filename", "%f.%C", "--debug-logfile", self.dir / "log"],
            cwd=self.inbox, env=env, stdin=subprocess.PIPE, stdout=self.output, stderr=subprocess.STDOUT, text=True)

    def text(self):
        return (self.dir / "output").read_text()

    def commands(self):
        return (self.dir / "commands").read_text().splitlines()

    def until(self, what, seconds=10):
        end = time.time() + seconds
        while not what():
            if time.time() > end:
                raise AssertionError(f"timed out\n{self.text()}")
            time.sleep(0.01)
        return self

    def connected(self, times=1):
        return self.until(lambda: self.text().count("Connected to") == times)

    def saved(self, count):
        return self.until(lambda: self.text().count("Saving file as") >= count, 20)

    def hand(self, action):
        with open(self.dir / "control", "a") as file:
            file.write(action + "\n")
        time.sleep(0.05)
        return self

    def send(self, line):
        self.process.stdin.write(line + "\n")
        self.process.stdin.flush()
        return self

    def on_card(self, slot=1):
        return {path.name: path.read_bytes() for path in (self.dir / "card" / str(slot)).iterdir()}

    def received(self):
        return {path.name: path.read_bytes() for path in self.inbox.iterdir()}

    def released(self):
        return [line.split()[1] for line in self.commands() if self.in_memory and line.startswith(RELEASE[self.brand])]

    def quit(self, close=False, errors=0, refused=(), within=2):
        start = time.time()
        if close:
            self.process.stdin.close()
        else:
            self.send("quit")
        code = self.process.wait(5)
        assert code == 0, f"exit code {code}\n{self.text()}"
        assert time.time() - start < within, "took too long to quit"
        assert self.text().count("*** Error") == errors, self.text()
        for command in self.commands():
            if self.in_memory and command.startswith("1008") and command.endswith("refused"):
                continue  # Nikon reports a released photo once more.
            if command.split()[0] in refused:
                continue
            assert "refused" not in command, f"the camera does not know {command}"
            if command.startswith(RELEASE.get(self.brand, "-")):
                assert self.in_memory, f"released a photo that is on the card: {command}"
                continue
            assert not any(command.startswith(code) for code in NEVER), f"must never be sent: {command}"


def same(got, want):
    assert sorted(got) == sorted(want), f"received {sorted(got)}, expected {sorted(want)}"
    for name in want:
        assert got[name] == want[name], f"the content of {name} differs"


def test_body_and_computer_shutter(brand):
    """One photo with the shutter button, one from the computer: both arrive as on the card, older photos do not."""
    camera = Camera(brand, old=3, memory=0).connected()
    old = camera.on_card()
    time.sleep(0.5)
    assert not camera.received()
    camera.hand("press").saved(2).send("capture").saved(4)
    assert camera.text().count("Capturing") == 1, camera.text()
    camera.quit()
    same(camera.received(), {name: data for name, data in camera.on_card().items() if name not in old})


def test_new_model(brand):
    """A model that is missing from the driver's table still receives and takes photos."""
    camera = Camera(brand, port=BRANDS[brand][:9] + "fff0", product=0xfff0).connected()
    camera.hand("press").saved(2).send("capture").saved(4).quit()
    same(camera.received(), camera.on_card())


def test_burst(brand):
    """Four photos from the computer, half a second apart, over a slow connection: none is lost."""
    camera = Camera(brand, size=2_000_000, speed=4000).connected()
    for _ in range(4):
        camera.send("capture")
        time.sleep(0.5)
    camera.saved(8).quit()
    same(camera.received(), camera.on_card())


def test_quick_clicks(brand):
    """The shutter three times at once: while the camera takes a photo it refuses the next one, which then waits."""
    camera = Camera(brand, files="JPG", exposure=700).connected()
    for _ in range(3):
        camera.send("capture")
    camera.saved(3).quit(refused=["9404", "9128", "9207", "90c8", "1016"])
    same(camera.received(), camera.on_card())


def test_shutter_refused(brand):
    """The camera cannot focus and refuses the shutter: says so without trying again. A Panasonic is asked again, as its
    answer is the same as when it takes a photo."""
    camera = Camera(brand, focus=0).connected()
    camera.send("capture").until(lambda: "capture failed" in camera.text())
    tries = sum(line.startswith(SHUTTER[brand]) for line in camera.commands())
    assert tries > 1 if brand == "panasonic" else tries == 1, f"tried {tries} times"
    told = re.findall(r"^camera: refused .+ (\w{4}) \(.+\): .+ a002$", camera.text(), re.M)
    assert told == [SHUTTER[brand].split()[0]], f"the command and the answer must be printed once:\n{camera.text()}"
    camera.quit(errors=1, refused=[SHUTTER[brand].split()[0]])


def test_shutter_while_receiving(brand):
    """The shutter while a photo arrives: brands that send in blocks do not wait for the rest of it."""
    camera = Camera(brand, files="RAW", size=8_000_000, speed=4000).connected().hand("press")
    camera.until(lambda: (camera.inbox / "tmpfile").exists() or brand == "sony")
    time.sleep(0.5)
    camera.send("capture").saved(2).quit()
    same(camera.received(), camera.on_card())
    if brand in ("panasonic", "canon", "nikon"):
        commands = camera.commands()
        shutter = next(i for i, line in enumerate(commands) if line.startswith(SHUTTER[brand]))
        first = next(line for line in commands if line.startswith("101b")).split()[1]
        assert any(line.startswith(f"101b {first}") for line in commands[shutter:]), "the shutter waited for the whole photo"


def test_events_dropped(brand):
    """Too many events during a long transfer, so the oldest are dropped: a photo taken then is found afterwards."""
    camera = Camera(brand, files="RAW", size=8_000_000, speed=4000).connected().hand("press")
    camera.until(lambda: (camera.inbox / "tmpfile").exists() or brand == "sony")
    camera.hand("press")
    for _ in range(12):
        camera.hand("noise")
    camera.saved(2).quit()
    same(camera.received(), camera.on_card())


def test_replug(brand):
    """Photos taken while unplugged arrive after plugging in again, older ones do not."""
    camera = Camera(brand, old=3, memory=0).connected()
    old = camera.on_card()
    camera.hand("press").saved(2)
    camera.hand("unplug").until(lambda: "Disconnected" in camera.text())
    camera.hand("press")
    camera.hand("plug").connected(2).saved(4)
    camera.hand("press").saved(6)
    camera.quit()
    same(camera.received(), {name: data for name, data in camera.on_card().items() if name not in old})


def test_list_refused_once(brand):
    """The card cannot be listed on connecting: tried again when idle, and photos taken while unplugged still arrive."""
    camera = Camera(brand, old=3, refuse=3).connected()
    old = camera.on_card()
    time.sleep(0.5)
    camera.hand("unplug").until(lambda: "Disconnected" in camera.text())
    camera.hand("press")
    camera.hand("plug").connected(2).saved(2)
    time.sleep(0.5)
    camera.quit(refused=["1007"])
    same(camera.received(), {name: data for name, data in camera.on_card().items() if name not in old})


def test_list_refused(brand):
    """The card was never listed during a connection: after the next one, its older photos do not count as new."""
    camera = Camera(brand, old=3, refuse=4).connected()
    old = camera.on_card()
    camera.hand("press").saved(2)
    camera.hand("unplug").until(lambda: "Disconnected" in camera.text())
    camera.hand("plug").connected(2).hand("press").saved(4)
    time.sleep(0.5)
    camera.quit(refused=["1007"])
    same(camera.received(), {name: data for name, data in camera.on_card().items() if name not in old})


def test_format(brand):
    """After a format the camera starts counting again: the same handle and name are another photo."""
    camera = Camera(brand).connected().hand("press").saved(2)
    first = camera.on_card()
    time.sleep(1)
    camera.hand("format").hand("press").saved(4).quit()
    got = camera.received()
    same({name: data for name, data in got.items() if "_1" not in name}, first)
    same({name.replace("_1", ""): data for name, data in got.items() if "_1" in name}, camera.on_card())


def test_unplug_while_receiving(brand):
    """Unplugged during a transfer: no partial file stays, and the photo arrives after plugging in again."""
    camera = Camera(brand, files="RAW", size=8_000_000, speed=4000).connected().hand("press")
    time.sleep(0.7)
    camera.hand("unplug").until(lambda: "Disconnected" in camera.text())
    assert not camera.received()
    if brand == "sony":
        camera.hand("plug").connected(2).quit()
        return
    camera.hand("plug").connected(2).saved(1).quit()
    same(camera.received(), camera.on_card())


def test_two_slots(brand):
    """The same photo on two cards arrives once."""
    camera = Camera(brand, slots=2, memory=0).connected().hand("press").saved(2)
    time.sleep(0.7)
    camera.quit()
    assert camera.text().count("Saving file as") == 2, camera.text()
    same(camera.received(), camera.on_card())


def test_memory(brand):
    """Photos only in the camera's memory are released once saved, so shooting goes on with room for just two shots."""
    camera = Camera(brand, memory=1, room=4).connected()
    for count in range(2, 12, 2):
        camera.hand("press").saved(count)
        camera.until(lambda: len(camera.released()) == count)
    camera.quit()
    assert sorted(camera.received().values()) == sorted(camera.on_card().values())
    log = [line for line in (camera.dir / "log").read_text().splitlines() if "(say): Saving" in line or f"(camera): {RELEASE[brand]}(" in line]
    assert all("Saving" in line for line in log[::2]) and not any("Saving" in line for line in log[1::2]), "released before it was saved"


def test_memory_before_connect(brand):
    """Photos already in the camera's memory arrive too and are released once saved, like those taken while unplugged."""
    camera = Camera(brand, old=3).connected().saved(6)
    camera.hand("unplug").until(lambda: "Disconnected" in camera.text())
    camera.hand("press")
    camera.hand("plug").connected(2).saved(8)
    camera.until(lambda: len(camera.released()) == 8).quit()
    same(camera.received(), camera.on_card())


def test_info_refused(brand):
    """The camera refuses the info of a photo once: it is looked up again and nothing is lost."""
    camera = Camera(brand, refuse=1).connected()
    camera.hand("press").saved(2).hand("press").saved(4).quit(refused=["1008"])
    same(camera.received(), camera.on_card())


def test_transfer_refused(brand):
    """The camera refuses a transfer while plugged in: it is tried again, nothing is lost and no partial file stays."""
    camera = Camera(brand, refuse=2).connected()
    camera.hand("press").saved(2).hand("press").saved(4)
    camera.quit(errors=camera.text().count("*** Error"), refused=["1009", "101b"])
    same(camera.received(), camera.on_card())


def test_cannot_save(brand):
    """The photo cannot be saved: says so once, leaves no partial file, keeps it in the camera's memory, and saves it as
    soon as that works."""
    camera = Camera(brand, files="JPG", memory=int(brand in RELEASE), before=lambda folder: (folder / "tmpfile").mkdir()).connected()
    camera.hand("press").until(lambda: "cannot save" in camera.text())
    time.sleep(1.2)
    assert not camera.released()
    (camera.inbox / "tmpfile").rmdir()
    camera.saved(1)
    if brand in RELEASE:
        camera.until(camera.released)
    camera.quit(errors=1)
    assert list(camera.received().values()) == list(camera.on_card().values())


def test_quit_while_receiving(brand):
    """Standard input closes while a photo on the card arrives: quits soon and leaves no partial file."""
    camera = Camera(brand, files="RAW", memory=0, size=60_000_000, speed=4000).connected().hand("press")
    time.sleep(0.7)
    camera.quit(close=True)
    assert not [name for name in camera.received() if name != "tmpfile"]
    if brand in ("panasonic", "canon", "nikon"):
        assert not camera.received()


def test_quit_while_receiving_memory(brand):
    """The arriving photo is only in the camera's memory: saved and released before quitting, or it would be lost."""
    camera = Camera(brand, files="RAW", memory=1, size=12_000_000, speed=4000).connected().hand("press")
    time.sleep(0.7)
    camera.quit(close=True, within=4)
    assert sorted(camera.received().values()) == sorted(camera.on_card().values())
    if brand in RELEASE:
        assert len(camera.released()) == 1


def test_idle(brand):
    """Does not keep asking when nothing happens."""
    camera = Camera(brand).connected()
    before = len(camera.commands())
    time.sleep(2)
    count = len(camera.commands()) - before
    camera.quit()
    assert count < 40, f"{count} requests in two seconds"


def test_existing_name(brand):
    """A file of the same name in the folder is not overwritten."""
    camera = Camera(brand, files="JPG", before=lambda folder: (folder / "P0000001.JPG").write_text("mine")).connected()
    camera.hand("press").saved(1).quit()
    got = camera.received()
    assert got.pop("P0000001.JPG") == b"mine"
    same(got, {"P0000001_1.JPG": camera.on_card()["P0000001.JPG"]})


def test_movie(brand):
    """Videos are skipped."""
    camera = Camera(brand, files="MOV,JPG").connected().hand("press").saved(1)
    camera.until(lambda: "Skipping" in camera.text()).quit()
    assert list(camera.received()) == ["P0000001.JPG"]


def test_detect(brand):
    """Lists cameras in the format of gphoto2."""
    folder = tempfile.mkdtemp(prefix="fake_camera_")
    text = subprocess.run([*EXE, "--auto-detect"], env={**os.environ, "FAKE_DIR": folder, "FAKE_BRAND": brand},
                          capture_output=True, text=True, check=True).stdout
    last = re.match(r"^(.+?)\s{2,}(usb:\S+|ptpip:\S+)\s*$", text.splitlines()[-1])
    assert last and last[2] == BRANDS[brand], text


def test_no_camera(brand):
    """No camera: says so and quits."""
    camera = Camera(brand, port="usb:ffff,ffff")
    assert camera.process.wait(5) == 4
    assert "*** Error" in camera.text()


def run(case):
    test, brand = case
    try:
        test(brand)
        return None
    except Exception as error:
        return f"{test.__name__}[{brand}] {test.__doc__}\n    {type(error).__name__}: {error}"


wanted = sys.argv[2] if len(sys.argv) > 2 else ""
# Sony keeps no videos in its memory. On Fujifilm new photos are found by their handles: a reused handle is missed, and
# what could not be listed counts as new.
SKIPPED = ["test_movie[sony]", "test_format[fuji]", "test_list_refused[fuji]", "test_list_refused_once[fuji]"]
SKIPPED += [f"test_memory[{brand}]" for brand in BRANDS if brand not in RELEASE]
SKIPPED += [f"test_memory_before_connect[{brand}]" for brand in BRANDS if brand != "fuji"]  # other brands do not list their memory
# Panasonic always saves to the card, and a tethered Sony always to its memory.
SKIPPED += ["test_quit_while_receiving_memory[panasonic]", "test_quit_while_receiving[sony]"]
cases = [(test, brand) for name, test in list(globals().items()) if name.startswith("test_") for brand in BRANDS
         if wanted in f"{name}[{brand}]" and f"{name}[{brand}]" not in SKIPPED]
with ThreadPoolExecutor(12) as pool:
    failures = [failure for failure in pool.map(run, cases) if failure]
print("\n".join(failures))
print(f"{len(cases) - len(failures)} / {len(cases)}")
sys.exit(bool(failures))
