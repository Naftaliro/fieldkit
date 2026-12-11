#!/usr/bin/env python3
"""fieldkit hardware test: load the CPU and the GPUs, watch temperatures,
power and the kernel log while they run, and write a pass/fail report.

    hwtest                         menu
    hwtest run --cpu --gpu -m 30   burn-in, 30 minutes
    hwtest run --gpu -m 10         GPUs only
    hwtest monitor                 dashboard without load
    hwtest inventory               what is in this machine

Needs stress-ng (CPU), gpustress (GPU, part of fieldkit) and nvidia-smi.
Python standard library only.
"""
import argparse
import curses
import datetime
import glob
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time

VERSION = "1.0"
RUN_BASE = "/run/fieldkit/runs"
HERE = os.path.dirname(os.path.abspath(__file__))
SAMPLE_SECONDS = 2
STICK_FLUSH_SECONDS = 60


# ---------------------------------------------------------------- helpers
def read(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return ""


def sh(cmd, timeout=30):
    """Run a command, return (exit status, output). Never raises."""
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=timeout)
        return p.returncode, p.stdout.strip()
    except (OSError, subprocess.TimeoutExpired) as e:
        return 127, str(e)


def num(text):
    """'78', '288.31', '[N/A]' -> float or None."""
    try:
        return float(text.strip().split()[0])
    except (ValueError, IndexError):
        return None


def fmt(v, pattern="%.0f", none="-"):
    return none if v is None else pattern % v


def hms(seconds):
    seconds = int(max(0, seconds))
    return "%02d:%02d:%02d" % (seconds // 3600, seconds % 3600 // 60, seconds % 60)


def find_tool(name):
    for cand in (os.path.join(HERE, name), os.path.join(HERE, "..", "gpustress", name)):
        if os.access(cand, os.X_OK) and os.path.isfile(cand):
            return cand
    return shutil.which(name)


# -------------------------------------------------------------- inventory
def inventory():
    dmi = lambda n: read("/sys/class/dmi/id/" + n)  # noqa: E731
    inv = {
        "vendor": dmi("sys_vendor"), "model": dmi("product_name"), "serial": dmi("product_serial"),
        "board": (dmi("board_vendor") + " " + dmi("board_name")).strip(),
        "bios": (dmi("bios_version") + " " + dmi("bios_date")).strip(),
    }
    models, sockets, cores, threads = set(), set(), set(), 0
    phys = core = ""
    for line in read("/proc/cpuinfo").splitlines():
        key, _, val = line.partition(":")
        key, val = key.strip(), val.strip()
        if key == "processor":
            threads += 1
        elif key == "model name":
            models.add(val)
        elif key == "physical id":
            phys = val
            sockets.add(val)
        elif key == "core id":
            core = val
            cores.add((phys, core))
    inv["cpu"] = ", ".join(sorted(models)) or "unknown CPU"
    inv["sockets"], inv["cores"], inv["threads"] = max(1, len(sockets)), max(1, len(cores)), threads
    m = re.search(r"MemTotal:\s+(\d+)", read("/proc/meminfo"))
    inv["ram_gib"] = int(m.group(1)) / 1048576 if m else 0
    rc, out = sh(["dmidecode", "-t", "17"])
    dimms = []
    if rc == 0:
        for block in out.split("\n\n"):
            size = re.search(r"^\s*Size: (\d+ [MGT]B)", block, re.M)
            if size:
                speed = re.search(r"^\s*Configured Memory Speed: (.+)$", block, re.M)
                dimms.append(size.group(1) + (" @ " + speed.group(1) if speed else ""))
    inv["dimms"] = dimms
    inv["nvidia"] = {}
    try:
        with open("/run/fieldkit/nvidia.json") as f:
            inv["nvidia"] = json.load(f)
    except (OSError, ValueError):
        pass
    rc, out = sh(["nvidia-smi", "--query-gpu=index,name,memory.total,serial,vbios_version,pci.bus_id,driver_version",
                  "--format=csv,noheader"])
    inv["gpus"] = [[c.strip() for c in line.split(",")] for line in out.splitlines()] if rc == 0 else []
    rc, out = sh(["lsblk", "-dno", "NAME,SIZE,TRAN,MODEL", "-e", "1,2,7,11"])  # no ram, floppy, loop, cdrom
    inv["disks"] = out.splitlines() if rc == 0 else []
    return inv


def inventory_text(inv):
    lines = [
        "System   %s %s" % (inv["vendor"], inv["model"]),
        "Serial   %s" % (inv["serial"] or "-"),
        "Board    %s" % (inv["board"] or "-"),
        "BIOS     %s" % (inv["bios"] or "-"),
        "CPU      %s" % inv["cpu"],
        "         %d socket(s), %d cores, %d threads" % (inv["sockets"], inv["cores"], inv["threads"]),
        "Memory   %.1f GiB usable" % inv["ram_gib"],
    ]
    if inv["dimms"]:
        kinds = {}
        for d in inv["dimms"]:
            kinds[d] = kinds.get(d, 0) + 1
        lines += ["         %d x %s" % (n, d) for d, n in kinds.items()]
    nv = inv["nvidia"]
    if inv["gpus"]:
        for g in inv["gpus"]:
            lines.append("GPU %-4s %s, %s, serial %s, VBIOS %s, PCI %s" % (g[0], g[1], g[2], g[3], g[4], g[5]))
        lines.append("         NVIDIA driver %s%s" % (inv["gpus"][0][6], " (%s modules)" % nv["modules"] if nv.get("modules") else ""))
    elif nv.get("gpus"):
        for g in nv["gpus"]:
            lines.append("GPU      %s at PCI %s: NOT WORKING" % (g.get("name", g["devid"]), g["pci"]))
        lines.append("         " + (nv.get("error") or "driver not loaded").replace("\n", "\n         "))
    else:
        lines.append("GPU      no NVIDIA GPU found")
    for note in nv.get("notes", []):
        lines.append("         note: " + note)
    lines += ["Disk     " + d for d in inv["disks"]]
    return "\n".join(lines)


# ----------------------------------------------------------------- events
class Events:
    """Problems seen during a run: from the kernel log and from the samplers."""
    RULES = [  # category, severity, pattern on a kernel log line
        ("GPU Xid error", "fail", r"NVRM: Xid"),
        ("GPU fell off the bus", "fail", r"fallen off the bus"),
        ("Machine check", "fail", r"mce: \[Hardware Error\]|Machine check events logged|Machine Check Exception"),
        ("Memory ECC uncorrected", "fail", r"EDAC .*\bUE\b"),
        ("Memory ECC corrected", "warn", r"EDAC .*\bCE\b"),
        ("PCIe uncorrected error", "fail", r"severity=Uncorrect|AER: .*(Uncorrect|Fatal)"),
        ("PCIe corrected error", "warn", r"severity=Corrected|AER: Correct"),
        ("CPU lockup", "fail", r"soft lockup|hard LOCKUP|detected stalls? on CPUs"),
        ("Out of memory", "fail", r"Out of memory: Killed"),
        ("Disk I/O error", "warn", r"I/O error, dev"),
        ("CPU thermal throttle", "warn", r"clock throttled|temperature above threshold"),
    ]

    def __init__(self, logpath):
        self.lock = threading.Lock()
        self.counts = {}   # category -> [severity, count, first message]
        self.last = ""
        self.log = open(logpath, "a", buffering=1)
        self.rules = [(c, s, re.compile(p)) for c, s, p in self.RULES]

    def add(self, category, severity, message):
        with self.lock:
            entry = self.counts.setdefault(category, [severity, 0, message])
            entry[1] += 1
            self.last = "%s: %s" % (category, message)
            self.log.write("%s %s [%s] %s\n" % (time.strftime("%H:%M:%S"), severity.upper(), category, message))

    def feed(self, line):
        for category, severity, rx in self.rules:
            if rx.search(line):
                self.add(category, severity, line)
                return

    def snapshot(self):
        with self.lock:
            return {k: list(v) for k, v in self.counts.items()}, self.last


def kmsg_watcher(events, stop):
    """Follow the kernel log from now on."""
    try:
        fd = os.open("/dev/kmsg", os.O_RDONLY)
        os.lseek(fd, 0, os.SEEK_END)
    except OSError:
        return
    while not stop.is_set():
        try:
            rec = os.read(fd, 8192).decode("utf-8", "replace")
        except OSError:      # overrun: records were dropped, keep reading
            continue
        head, _, msg = rec.partition(";")
        events.feed(msg.split("\n", 1)[0])


# ---------------------------------------------------------------- sampler
GPU_BASE = ["index", "pci.bus_id", "name", "temperature.gpu", "fan.speed", "power.draw", "power.limit",
            "utilization.gpu", "memory.used", "memory.total"]
GPU_EXTRA = [  # tried in order; drivers differ in which names they know
    ["clocks_event_reasons.hw_thermal_slowdown", "clocks_event_reasons.sw_thermal_slowdown",
     "clocks_event_reasons.hw_power_brake_slowdown", "pcie.link.gen.current", "pcie.link.width.current"],
    ["clocks_throttle_reasons.hw_thermal_slowdown", "clocks_throttle_reasons.sw_thermal_slowdown",
     "clocks_throttle_reasons.hw_power_brake_slowdown", "pcie.link.gen.current", "pcie.link.width.current"],
    [],
]


def query_gpus(state):
    """Return (list of gpu dicts, error text). state remembers which field set works."""
    if not shutil.which("nvidia-smi"):
        return [], ""
    while True:
        extra = GPU_EXTRA[state.setdefault("set", 0)]
        rc, out = sh(["nvidia-smi", "--query-gpu=" + ",".join(GPU_BASE + extra), "--format=csv,noheader,nounits"], 20)
        if rc == 0 or state["set"] == len(GPU_EXTRA) - 1 or state.get("locked"):
            break
        state["set"] += 1
    if rc != 0:
        return [], out.splitlines()[-1] if out else "nvidia-smi failed"
    state["locked"] = True
    gpus = []
    for line in out.splitlines():
        c = [x.strip() for x in line.split(", ")]
        if len(c) < len(GPU_BASE):
            continue
        bus = c[1].split(":")
        g = {"index": c[0], "pci": ":".join(bus[-2:]).split(".")[0].lower() if len(bus) >= 2 else c[1], "name": c[2],
             "temp": num(c[3]), "fan": num(c[4]), "power": num(c[5]), "plimit": num(c[6]), "util": num(c[7]),
             "mem_used": num(c[8]), "mem_total": num(c[9]), "throttle": "", "link": "", "stress": None}
        if extra:
            why = [n for n, v in zip(("thermal", "thermal (driver)", "power brake"), c[10:13]) if v == "Active"]
            g["throttle"] = ", ".join(why)
            if num(c[13]) is not None and num(c[14]) is not None:
                g["link"] = "gen%d x%d" % (num(c[13]), num(c[14]))
        gpus.append(g)
    return gpus, ""


def read_temps():
    """All hwmon temperatures as {chip: {label: degrees}} plus fans as {label: rpm}."""
    temps, fans = {}, {}
    for h in glob.glob("/sys/class/hwmon/hwmon*"):
        chip = read(h + "/name") or os.path.basename(h)
        for f in glob.glob(h + "/temp*_input"):
            try:
                v = int(read(f)) / 1000.0
            except ValueError:
                continue
            if -40 < v < 150:
                temps.setdefault(chip, {})[read(f[:-6] + "_label") or os.path.basename(f)[:-6]] = v
        for f in glob.glob(h + "/fan*_input"):
            try:
                rpm = int(read(f))
            except ValueError:
                continue
            if rpm > 0:
                fans["%s %s" % (chip, read(f[:-6] + "_label") or os.path.basename(f)[:-6])] = rpm
    return temps, fans


def cpu_temp_of(temps):
    for chip in ("k10temp", "zenpower", "coretemp"):
        if chip in temps:
            t = temps[chip]
            for label in ("Tctl", "Tdie"):
                if label in t:
                    return t[label]
            pk = [v for k, v in t.items() if k.startswith("Package")]
            return max(pk or t.values())
    for chip in ("cpu_thermal", "acpitz"):
        if chip in temps:
            return max(temps[chip].values())
    return None


class Sampler(threading.Thread):
    def __init__(self, run):
        super().__init__(daemon=True)
        self.run_ = run
        self.lock = threading.Lock()
        self.snap = None
        self.maxv = {}
        self.prev_stat = None
        self.gpu_state = {}
        self.gpu_seen = 0
        self.gpu_lost = False
        self.throttled = set()
        self.ipmi = []
        self.csv = None

    def track(self, key, value):
        if value is not None and value > self.maxv.get(key, -1e9):
            self.maxv[key] = value

    def cpu_usage(self):
        stat = {}
        for line in read("/proc/stat").splitlines():
            if line.startswith("cpu"):
                p = line.split()
                v = [int(x) for x in p[1:9]]
                stat[p[0]] = (sum(v), v[3] + v[4])
        prev, self.prev_stat = self.prev_stat, stat
        if not prev:
            return None, 0, len(stat) - 1
        use = {}
        for k, (tot, idle) in stat.items():
            dt = tot - prev.get(k, (0, 0))[0]
            use[k] = 100.0 * (1 - (idle - prev.get(k, (0, 0))[1]) / dt) if dt > 0 else 0.0
        busy = sum(1 for k, v in use.items() if k != "cpu" and v > 90)
        return use.get("cpu"), busy, len(stat) - 1

    def sample(self):
        r = self.run_
        s = {"t": time.time() - r.t0}
        s["cpu_util"], s["cpu_busy"], s["ncpu"] = self.cpu_usage()
        mhz = []
        for f in glob.glob("/sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq"):
            try:
                mhz.append(int(read(f)) / 1000.0)
            except ValueError:
                pass
        s["mhz_avg"] = sum(mhz) / len(mhz) if mhz else None
        s["load1"] = num(read("/proc/loadavg"))
        mi = dict(re.findall(r"^(\w+):\s+(\d+)", read("/proc/meminfo"), re.M))
        s["mem_total"] = int(mi.get("MemTotal", 0)) / 1048576
        s["mem_used"] = s["mem_total"] - int(mi.get("MemAvailable", 0)) / 1048576
        temps, fans = read_temps()
        s["cpu_temp"] = cpu_temp_of(temps)
        s["temps"] = {chip: max(v.values()) for chip, v in temps.items() if chip not in ("k10temp", "zenpower", "coretemp")}
        s["fans"] = fans
        s["ipmi"] = self.ipmi
        self.track("cpu_temp", s["cpu_temp"])
        for chip, v in s["temps"].items():
            self.track("temp " + chip, v)

        gpus, err = query_gpus(self.gpu_state)
        s["gpus"], s["gpu_error"] = gpus, err
        self.gpu_seen = max(self.gpu_seen, len(gpus))
        if (err or len(gpus) < self.gpu_seen) and self.gpu_seen and not self.gpu_lost:
            self.gpu_lost = True
            r.events.add("GPU stopped responding", "fail", err or "nvidia-smi now lists %d of %d GPUs" % (len(gpus), self.gpu_seen))
        stress = {}
        try:
            with open(r.gpu_status) as f:
                for d in json.load(f)["devices"]:
                    stress[d["pci"] or "#%d" % d["index"]] = d
        except (OSError, ValueError, KeyError):
            pass
        s["stress_unmatched"] = []
        for g in gpus:
            g["stress"] = stress.pop(g["pci"], None)
            for key in ("temp", "power", "fan", "util"):
                self.track("gpu%s %s" % (g["index"], key), g[key])
            if g["throttle"] and g["index"] not in self.throttled:
                self.throttled.add(g["index"])
                r.events.add("GPU throttling", "warn", "GPU %s slowed itself down: %s" % (g["index"], g["throttle"]))
        s["stress_unmatched"] = list(stress.values())   # devices nvidia-smi does not list
        with self.lock:
            self.snap = s
        self.write_csv(s)

    def write_csv(self, s):
        row = [("time", time.strftime("%H:%M:%S")), ("elapsed_s", "%.0f" % s["t"]),
               ("cpu_util_pct", fmt(s["cpu_util"], "%.1f", "")), ("cpu_temp_c", fmt(s["cpu_temp"], "%.1f", "")),
               ("cpu_mhz_avg", fmt(s["mhz_avg"], "%.0f", "")), ("load1", fmt(s["load1"], "%.1f", "")),
               ("mem_used_gib", "%.1f" % s["mem_used"])]
        for g in s["gpus"]:
            p = "gpu%s_" % g["index"]
            st = g["stress"] or {}
            row += [(p + "temp_c", fmt(g["temp"], "%.0f", "")), (p + "power_w", fmt(g["power"], "%.1f", "")),
                    (p + "util_pct", fmt(g["util"], "%.0f", "")), (p + "fan_pct", fmt(g["fan"], "%.0f", "")),
                    (p + "mem_used_mib", fmt(g["mem_used"], "%.0f", "")), (p + "loops", str(st.get("loops", ""))),
                    (p + "errors", str(st.get("errors", "")))]
        if self.csv is None:
            self.csv = open(os.path.join(self.run_.dir, "samples.csv"), "w", buffering=1)
            self.csv.write(",".join(k for k, _ in row) + "\n")
        self.csv.write(",".join(v for _, v in row) + "\n")

    def run(self):
        while not self.run_.stop.is_set():
            t = time.time()
            try:
                self.sample()
            except Exception as e:   # a broken sensor must not end the test
                self.run_.events.add("Monitoring error", "warn", repr(e))
            self.run_.stop.wait(max(0.2, SAMPLE_SECONDS - (time.time() - t)))

    def latest(self):
        with self.lock:
            return self.snap


def ipmi_watcher(sampler, stop):
    """Fans, power and temperatures from the BMC, when the board has one."""
    sh(["modprobe", "-a", "ipmi_si", "ipmi_devintf"])
    if not (os.path.exists("/dev/ipmi0") and shutil.which("ipmitool")):
        return
    while not stop.is_set():
        rc, out = sh(["ipmitool", "sdr", "elist", "full"], 40)
        vals = []
        if rc == 0:
            for line in out.splitlines():
                c = [x.strip() for x in line.split("|")]
                if len(c) >= 5 and re.search(r"RPM|Watts|degrees C", c[4]):
                    v = num(c[4])
                    unit = "RPM" if "RPM" in c[4] else "W" if "Watts" in c[4] else "C"
                    if v is not None:
                        vals.append((c[0], v, unit))
                        sampler.track("bmc %s (%s)" % (c[0], unit), v)
        sampler.ipmi = vals
        stop.wait(20)


# -------------------------------------------------------------------- run
class Run:
    def __init__(self, cpu, gpu, seconds, plain=False):
        self.want_cpu, self.want_gpu, self.seconds, self.plain = cpu, gpu, seconds, plain
        self.monitor_only = not (cpu or gpu)
        self.stamp = time.strftime("%Y%m%d-%H%M%S")
        self.dir = os.path.join(RUN_BASE, self.stamp)
        os.makedirs(self.dir, exist_ok=True)
        self.gpu_status = os.path.join(self.dir, "gpustress-status.json")
        self.stop = threading.Event()
        self.events = Events(os.path.join(self.dir, "events.log"))
        self.inv = inventory()
        self.t0 = time.time()
        self.aborted = False
        self.procs = {}        # name -> Popen
        self.notes = []        # things not tested, shown in the report
        self.mode = "monitor" if self.monitor_only else "+".join(n for n, on in (("CPU", cpu), ("GPU", gpu)) if on)

    # -- workloads
    def start(self):
        gpus, err = query_gpus({})
        if self.want_gpu:
            tool = find_tool("gpustress")
            if not gpus:
                nv = self.inv["nvidia"]
                why = nv.get("error") or err or "no NVIDIA GPU found"
                self.notes.append("GPU NOT TESTED: " + why.splitlines()[0])
                if nv.get("gpus"):   # a card is there but unusable: that is a finding
                    self.events.add("GPU driver", "fail", why.splitlines()[0])
                self.want_gpu = False
            elif not tool:
                self.notes.append("GPU NOT TESTED: gpustress is missing")
                self.want_gpu = False
            else:
                cmd = [tool, "-t", str(self.seconds), "-i", "10", "--status", self.gpu_status]
                cmd += os.environ.get("FIELDKIT_GPUSTRESS_ARGS", "").split()
                self.spawn("gpustress", cmd)
        if self.want_cpu:
            if not shutil.which("stress-ng"):
                self.notes.append("CPU NOT TESTED: stress-ng is missing")
                self.want_cpu = False
            else:
                threads = os.cpu_count() or 1
                # Leave one thread per GPU free so the GPU tests are fed at full speed.
                workers = max(1, threads - len(gpus)) if self.want_gpu else threads
                self.spawn("stress-ng", ["stress-ng", "--cpu", str(workers), "--cpu-method", "matrixprod", "--verify",
                                         "--metrics-brief", "--timeout", "%ds" % self.seconds])
        for target, args in ((kmsg_watcher, (self.events, self.stop)),):
            threading.Thread(target=target, args=args, daemon=True).start()
        self.sampler = Sampler(self)
        threading.Thread(target=ipmi_watcher, args=(self.sampler, self.stop), daemon=True).start()
        self.sampler.start()

    def spawn(self, name, cmd):
        log = open(os.path.join(self.dir, name + ".log"), "w")
        log.write("$ %s\n" % " ".join(cmd))
        log.flush()
        self.procs[name] = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)

    def running(self):
        return [n for n, p in self.procs.items() if p.poll() is None]

    def finished(self):
        if self.monitor_only:
            return False
        if not self.running():
            return True
        return time.time() - self.t0 > self.seconds + 120   # workloads overran: stop them

    def shutdown(self):
        for p in self.procs.values():
            if p.poll() is None:
                try:
                    os.killpg(p.pid, signal.SIGINT)
                except OSError:
                    pass
        deadline = time.time() + 20
        for p in self.procs.values():
            try:
                p.wait(max(0.1, deadline - time.time()))
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except OSError:
                    pass
        time.sleep(SAMPLE_SECONDS + 0.5)   # one more sample with the final GPU status
        self.stop.set()

    # -- result
    def verdict(self):
        fails, warns = [], []
        elapsed = time.time() - self.t0
        cut_short = self.aborted or elapsed < self.seconds - 5
        for name, p in self.procs.items():
            rc = p.returncode
            if name == "gpustress":
                if rc == 1:
                    fails.append("GPU returned wrong results (see gpustress.log)")
                elif rc == 2:
                    fails.append("GPU or driver failed during the test (see gpustress.log)")
                elif rc not in (0, None, -2, -9) or (rc in (-2, -9) and not self.aborted):
                    fails.append("gpustress did not run properly (exit %s, see gpustress.log)" % rc)
            elif rc not in (0, None) and not (self.aborted and rc in (-2, -9, 2)):
                fails.append("stress-ng reported a CPU failure (exit %s, see stress-ng.log)" % rc)
        counts, _ = self.events.snapshot()
        for cat, (sev, n, msg) in sorted(counts.items()):
            (fails if sev == "fail" else warns).append("%s x%d: %s" % (cat, n, msg[:160]))
        snap = self.sampler.latest() or {}
        for g in snap.get("gpus", []):
            st = g.get("stress")
            if self.want_gpu and not st:
                warns.append("GPU %s (%s) was not exercised by gpustress" % (g["index"], g["name"]))
        if self.monitor_only:
            word = "MONITOR"
        elif fails:
            word = "FAIL"
        elif cut_short:
            word = "ABORTED"
        elif warns or self.notes:
            word = "WARN"
        else:
            word = "PASS"
        return word, fails, warns, elapsed

    def report(self):
        word, fails, warns, elapsed = self.verdict()
        snap = self.sampler.latest() or {}
        out = ["fieldkit hardware test %s" % VERSION, "=" * 60,
               "Result   %s" % word,
               "Test     %s, %s of %s planned" % (self.mode, hms(elapsed), hms(self.seconds) if self.seconds else "-"),
               "Started  %s" % datetime.datetime.fromtimestamp(self.t0).strftime("%Y-%m-%d %H:%M:%S"), ""]
        out += [inventory_text(self.inv), ""]
        if fails:
            out += ["FAILURES"] + ["  - " + f for f in fails] + [""]
        if warns:
            out += ["WARNINGS"] + ["  - " + w for w in warns] + [""]
        if self.notes:
            out += ["NOT TESTED"] + ["  - " + n for n in self.notes] + [""]
        out.append("GPU results")
        if not snap.get("gpus"):
            out.append("  none")
        for g in snap.get("gpus", []):
            st = g.get("stress")
            mx = self.sampler.maxv
            line = "  GPU %s %s: max %s C, max %s W" % (
                g["index"], g["name"], fmt(mx.get("gpu%s temp" % g["index"])), fmt(mx.get("gpu%s power" % g["index"])))
            if st:
                line += ", %d loops, %.1f GB memory held, %.1f GB verified, %d errors%s" % (
                    st["loops"], st["mem_held"] / 2**30, st["mem_verified"] / 2**30, st["errors"],
                    "  [%s]" % st["message"] if st["message"] else "")
            elif self.want_gpu:
                line += ", NOT TESTED"
            out.append(line)
        for st in snap.get("stress_unmatched", []):
            out.append("  Test device %d %s (not listed by nvidia-smi): %d loops, %.1f GB verified, %d errors" % (
                st["index"], st["name"], st["loops"], st["mem_verified"] / 2**30, st["errors"]))
        out += ["", "Highest readings"]
        for key in sorted(self.sampler.maxv):
            if not key.startswith("gpu"):
                out.append("  %-34s %.0f" % (key, self.sampler.maxv[key]))
        out += ["", "Files: samples.csv (every %d s), events.log, stress-ng.log, gpustress.log" % SAMPLE_SECONDS, ""]
        text = "\n".join(out)
        with open(os.path.join(self.dir, "report.txt"), "w") as f:
            f.write(text)
        return word, text

    def status_line(self, word):
        inv = self.inv
        return "%s  %-8s %-8s %s  %s %s  SN %s  %d GPU  %s" % (
            datetime.datetime.fromtimestamp(self.t0).strftime("%Y-%m-%d %H:%M"), word, self.mode,
            hms(time.time() - self.t0), inv["vendor"], inv["model"], inv["serial"] or "-", len(inv["gpus"]), self.stamp)


# ------------------------------------------------------------- the stick
def stick_root():
    """Where the fieldkit stick is mounted: (path, needs_remount)."""
    if os.path.isdir("/run/live/medium/live"):
        return "/run/live/medium", True
    up = os.path.abspath(os.path.join(HERE, "..", ".."))
    if os.path.isfile(os.path.join(up, "boot", "grub", "fieldkit.id")):
        return up, False
    dev, mnt = "/dev/disk/by-label/FIELDKIT", "/run/fieldkit/stick"
    if os.path.exists(dev):
        os.makedirs(mnt, exist_ok=True)
        if not os.path.ismount(mnt):
            sh(["mount", "-o", "ro", dev, mnt])
        if os.path.ismount(mnt):
            return mnt, True
    return None, False


def save_to_stick(run, status_line=None):
    """Copy the run folder to reports/ on the stick. Returns the folder or None."""
    root, remount = stick_root()
    if not root:
        return None
    serial = re.sub(r"[^A-Za-z0-9._-]", "", run.inv["serial"] or "") or "noserial"
    dest = os.path.join(root, "reports", "%s_%s" % (serial, run.stamp))
    try:
        if remount and sh(["mount", "-o", "remount,rw", root])[0] != 0:
            return None
        os.makedirs(dest, exist_ok=True)
        for name in os.listdir(run.dir):
            if not name.endswith(".tmp"):
                shutil.copyfile(os.path.join(run.dir, name), os.path.join(dest, name))
        if status_line:
            with open(os.path.join(root, "reports", "hwtest-status.txt"), "a") as f:
                f.write(status_line + "\r\n")
        return dest
    except OSError:
        return None
    finally:
        sh(["sync"])
        if remount:
            sh(["mount", "-o", "remount,ro", root])


# ---------------------------------------------------------------- display
def bar(pct, width=10):
    n = 0 if pct is None else int(round(max(0, min(100, pct)) / 100.0 * width))
    return "[" + "#" * n + "." * (width - n) + "]"


def screen_lines(run):
    """The dashboard as a list of (text, style) where style is '', 'ok', 'warn', 'fail', 'head'."""
    s = run.sampler.latest()
    inv = run.inv
    elapsed = time.time() - run.t0
    clock = hms(elapsed) + (" / " + hms(run.seconds) if run.seconds else "")
    L = [("fieldkit %s test   %s %s   SN %s" % (run.mode, inv["vendor"], inv["model"], inv["serial"] or "-"), "head"),
         ("elapsed %s   %s" % (clock, "running: " + ", ".join(run.running()) if run.running() else
                               ("no load, monitoring only" if run.monitor_only else "finishing")), ""), ("", "")]
    if not s:
        return L + [("collecting first readings...", "")]
    mx = run.sampler.maxv
    L.append(("CPU  %s" % inv["cpu"], "head"))
    L.append(("     load %s %4s%%   %d of %d threads busy   temp %s C (max %s)   %s MHz avg" % (
        bar(s["cpu_util"]), fmt(s["cpu_util"]), s["cpu_busy"], s["ncpu"], fmt(s["cpu_temp"]), fmt(mx.get("cpu_temp")),
        fmt(s["mhz_avg"])), ""))
    L.append(("RAM  %.1f of %.1f GiB in use" % (s["mem_used"], s["mem_total"]), ""))
    L.append(("", ""))
    if s["gpu_error"]:
        L.append(("GPU  nvidia-smi: " + s["gpu_error"], "fail"))
    elif not s["gpus"]:
        L.append(("GPU  " + (run.notes[0] if run.notes and "GPU" in run.notes[0] else "no NVIDIA GPU found"), "warn"))
    for g in s["gpus"]:
        L.append(("GPU%s %s   PCI %s %s" % (g["index"], g["name"], g["pci"], g["link"]), "head"))
        L.append(("     load %s %4s%%   temp %s C (max %s)   fan %s%%   power %s of %s W (max %s)" % (
            bar(g["util"]), fmt(g["util"]), fmt(g["temp"]), fmt(mx.get("gpu%s temp" % g["index"])), fmt(g["fan"]),
            fmt(g["power"]), fmt(g["plimit"]), fmt(mx.get("gpu%s power" % g["index"]))), ""))
        mem = "     memory %s of %s MiB" % (fmt(g["mem_used"]), fmt(g["mem_total"]))
        st = g["stress"]
        if st:
            style = "fail" if st["errors"] or st["state"] == "failed" else "ok"
            L.append((mem + "   test %s: %d loops, %.1f GB verified, %d errors %s" % (
                st["state"], st["loops"], st["mem_verified"] / 2**30, st["errors"], st["message"]), style))
        else:
            L.append((mem, ""))
        if g["throttle"]:
            L.append(("     THROTTLING: " + g["throttle"], "warn"))
    for st in s["stress_unmatched"]:
        L.append(("GPU test device %d %s: %s, %d loops, %d errors" % (st["index"], st["name"], st["state"], st["loops"],
                                                                     st["errors"]), "fail" if st["errors"] else "ok"))
    L.append(("", ""))
    fans = ["%s %d" % (n, v) for n, v, u in s["ipmi"] if u == "RPM"] or ["%s %d" % kv for kv in sorted(s["fans"].items())]
    watts = ["%s %d W" % (n, v) for n, v, u in s["ipmi"] if u == "W"]
    other = ["%s %d C" % (n, v) for n, v, u in s["ipmi"] if u == "C"] or ["%s %d C" % kv for kv in sorted(s["temps"].items())]
    for title, items in (("Fans (RPM)", fans), ("Power", watts), ("Other temperatures", other)):
        if items:
            L.append(("%s: %s" % (title, "   ".join(items[:12])), ""))
    counts, last = run.events.snapshot()
    L.append(("", ""))
    if counts:
        for cat, (sev, n, _) in sorted(counts.items()):
            L.append(("%s  %s x%d" % ("FAIL" if sev == "fail" else "WARN", cat, n), sev))
        L.append(("last: " + last[:200], ""))
    else:
        L.append(("No errors from the kernel, the GPUs or the tests so far.", "ok"))
    return L


def ui_curses(stdscr, run):
    curses.curs_set(0)
    stdscr.timeout(500)
    styles = {"": 0, "head": curses.A_BOLD}
    if curses.has_colors():
        curses.use_default_colors()
        for i, (name, color) in enumerate((("ok", curses.COLOR_GREEN), ("warn", curses.COLOR_YELLOW), ("fail", curses.COLOR_RED),
                                           ("head", curses.COLOR_MAGENTA)), 1):
            curses.init_pair(i, color, -1)
            styles[name] = curses.color_pair(i) | curses.A_BOLD
    else:
        styles.update(ok=0, warn=curses.A_BOLD, fail=curses.A_REVERSE)
    last_flush = time.time()
    while not run.finished():
        stdscr.erase()
        h, w = stdscr.getmaxyx()
        for y, (text, style) in enumerate(screen_lines(run)[:h - 1]):
            try:
                stdscr.addnstr(y, 0, text, w - 1, styles[style])
            except curses.error:
                pass
        try:
            stdscr.addnstr(h - 1, 0, "q = stop the test", w - 1, curses.A_REVERSE)
        except curses.error:
            pass
        stdscr.refresh()
        key = stdscr.getch()
        if key in (ord("q"), ord("Q")):
            run.aborted = not run.monitor_only
            break
        if time.time() - last_flush > STICK_FLUSH_SECONDS:
            last_flush = time.time()
            save_to_stick(run)


def ui_plain(run):
    last_flush = shown = time.time()
    try:
        while not run.finished():
            time.sleep(1)
            if time.time() - shown >= 10:
                shown = time.time()
                s = run.sampler.latest()
                if s:
                    gp = "  ".join("gpu%s %sC %sW %s%%" % (g["index"], fmt(g["temp"]), fmt(g["power"]), fmt(g["util"])) for g in s["gpus"])
                    counts, _ = run.events.snapshot()
                    print("[%s] cpu %s%% %sC  %s  problems: %d" % (hms(s["t"]), fmt(s["cpu_util"]), fmt(s["cpu_temp"]), gp, len(counts)), flush=True)
            if time.time() - last_flush > STICK_FLUSH_SECONDS:
                last_flush = time.time()
                save_to_stick(run)
    except KeyboardInterrupt:
        run.aborted = not run.monitor_only


def do_run(cpu, gpu, seconds, plain=False):
    run = Run(cpu, gpu, seconds, plain)
    run.start()
    quiet = None
    if plain or not sys.stdout.isatty():
        ui_plain(run)
    else:
        quiet = read("/proc/sys/kernel/printk")
        sh(["dmesg", "-n", "1"])          # keep kernel messages off the dashboard
        try:
            curses.wrapper(ui_curses, run)
        except KeyboardInterrupt:
            run.aborted = not run.monitor_only
    print("Stopping the tests and writing the report...", flush=True)
    run.shutdown()
    if quiet:
        sh(["dmesg", "-n", quiet.split()[0]])
    word, text = run.report()
    saved = save_to_stick(run, None if run.monitor_only else run.status_line(word))
    print("\n" + text)
    print("Report folder: %s" % (saved or run.dir + "  (in memory only: the stick was not found)"))
    print("\nRESULT: %s" % word, flush=True)
    return {"PASS": 0, "MONITOR": 0, "WARN": 0, "ABORTED": 3}.get(word, 1)


# ------------------------------------------------------------------- menu
def ask(prompt, default=""):
    try:
        return input(prompt).strip() or default
    except EOFError:
        return default


def ask_minutes():
    while True:
        text = ask("How many minutes? [30] ", "30")
        try:
            if float(text) > 0:
                return int(float(text) * 60)
        except ValueError:
            pass
        print("Enter a number of minutes, for example 30.")


def menu():
    while True:
        inv = inventory()
        os.system("clear")
        print("\033[1;35mfieldkit hardware test %s\033[0m\n" % VERSION)
        print(inventory_text(inv))
        print("""
  1  Full burn-in: CPU and GPUs together
  2  CPU only
  3  GPUs only
  4  Monitor only (temperatures, power, load; no test)
  5  btop (processes and CPU)        6  nvtop (GPUs)
  7  Turn on SSH so you can watch from another machine
  8  Shell                           9  Reboot        0  Power off
""")
        choice = ask("Choose: ")
        if choice in ("1", "2", "3"):
            seconds = ask_minutes()
            do_run(choice in ("1", "2"), choice in ("1", "3"), seconds)
            ask("\nPress Enter for the menu. ")
        elif choice == "4":
            do_run(False, False, 0)
        elif choice in ("5", "6"):
            os.system("btop" if choice == "5" else "nvtop")
        elif choice == "7":
            print("\nSet a password for root on this live system (it is gone after reboot):")
            if os.system("passwd root") == 0:
                os.system("ssh-keygen -A >/dev/null && systemctl start ssh")
                print("\nSSH is on. Addresses of this machine:")
                os.system("ip -brief -4 addr show scope global")
                print("\nConnect with:  ssh root@ADDRESS     then run: hwtest monitor")
            ask("\nPress Enter for the menu. ")
        elif choice == "8":
            print("\nType 'exit' to come back to the menu.")
            os.system("bash")
        elif choice == "9":
            os.system("systemctl reboot")
            time.sleep(30)
        elif choice == "0":
            os.system("systemctl poweroff")
            time.sleep(30)


def main():
    ap = argparse.ArgumentParser(description="fieldkit hardware test")
    sub = ap.add_subparsers(dest="cmd")
    r = sub.add_parser("run", help="run a test")
    r.add_argument("--cpu", action="store_true")
    r.add_argument("--gpu", action="store_true")
    r.add_argument("-m", "--minutes", type=float, default=30)
    r.add_argument("--seconds", type=int, help="instead of --minutes")
    r.add_argument("--plain", action="store_true", help="plain text lines instead of the dashboard")
    sub.add_parser("monitor", help="dashboard without load")
    sub.add_parser("inventory", help="list the hardware")
    a = ap.parse_args()
    if os.geteuid() != 0:
        sys.exit("Run as root: sudo %s" % " ".join(sys.argv))
    if a.cmd == "run":
        if not (a.cpu or a.gpu):
            a.cpu = a.gpu = True
        return do_run(a.cpu, a.gpu, a.seconds or int(a.minutes * 60), a.plain)
    if a.cmd == "monitor":
        return do_run(False, False, 0)
    if a.cmd == "inventory":
        print(inventory_text(inventory()))
        return 0
    return menu()


if __name__ == "__main__":
    sys.exit(main())
