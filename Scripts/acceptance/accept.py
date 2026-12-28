#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compares two versions of L'Esclop on the same real files and says pass or fail for each.

usage: accept.py <before> <candidate> <inputs> <out> [--only crop,fit,pdf,watch,batch,speed]

<before> and <candidate> are checkouts, each with its own Binaries/ (engine, ffmpeg, gifsicle).
<inputs> is what fetch.py filled. Everything written goes under <out>: results.tsv, results.json
and the files made. Exit code: 0 when nothing failed, 1 when something did, 2 when it could not run.
"""
import argparse, collections, concurrent.futures as futures, glob, hashlib, json, os, random, re, shutil, signal, statistics, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
VERSIONS = ("before", "candidate")
rows = []


def record(section, name, check, state, detail=""):
    """state: pass, note (a difference that is no fault) or fail."""
    rows.append(dict(section=section, file=name, check=check, state=state, detail=str(detail)))
    if state == "fail":
        print(f"  FAIL {section} {name} {check}: {detail}", flush=True)


def judge(section, name, check, good, detail=""):
    record(section, name, check, "pass" if good else "fail", detail)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


class Lab:
    def __init__(self, options):
        self.options = options
        self.out = os.path.realpath(options.out)
        self.checkout = {v: os.path.realpath(getattr(options, v)) for v in VERSIONS}
        os.makedirs(self.out, exist_ok=True)
        for v in VERSIONS:
            for tool in ("esclop-engine", "ffmpeg", "gifsicle"):
                if not os.access(os.path.join(self.checkout[v], "Binaries", tool), os.X_OK):
                    sys.exit(f"{v} has no Binaries/{tool}")

    def build(self):
        for v in VERSIONS:
            subprocess.run([os.path.join(HERE, "build.sh"), self.checkout[v], self.path(v)], check=True, stdout=subprocess.DEVNULL, stderr=open(self.path(v + "-build.log"), "w"))

    def path(self, *parts):
        path = os.path.join(self.out, *parts)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        return path

    def probe(self, version, mode, spec, tag, limit=1800, extra=(), at_once=None):
        """One run of the probe in a support folder of its own; its whole process group dies with it."""
        base = self.path("runs", f"{tag}-{version}", "")
        if self.options.reuse and os.path.exists(base + "out.json"):
            return json.load(open(base + "out.json"))
        shutil.rmtree(base, ignore_errors=True)
        os.makedirs(base + "tmp")
        with open(base + "in.json", "w") as handle:
            json.dump(spec, handle)
        env = {k: v for k, v in os.environ.items() if not k.startswith("ESCLOP_")}
        env.update(ESCLOP_SUPPORT_DIR=base + "support", ESCLOP_NO_APP="1", ESCLOP_LANGUAGE="en", TMPDIR=base + "tmp/",
                   ESCLOP_BIN=os.path.join(self.checkout[version], "Binaries"))
        command = [self.path(version, "probe"), mode, base + "in.json", base + "out.json"] + ([str(at_once)] if at_once else []) + list(extra)
        started = time.time()
        process = subprocess.Popen(command, env=env, start_new_session=True, stdout=subprocess.DEVNULL, stderr=open(base + "err.txt", "w"))
        try:
            process.wait(limit)
        except subprocess.TimeoutExpired:
            return {"hang": True, "seconds": time.time() - started}
        finally:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            process.wait()
            self.forget_settings(base + "support")
        if process.returncode != 0 or not os.path.exists(base + "out.json"):
            return {"crash": process.returncode, "error": open(base + "err.txt").read()[-400:]}
        return json.load(open(base + "out.json"))

    @staticmethod
    def forget_settings(support):
        """The version keeps the settings of a support folder in a preferences file named by its hash."""
        name = "dev.esclop.support." + hashlib.sha256(support.encode()).hexdigest()[:16]
        subprocess.run(["defaults", "delete", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            os.remove(os.path.expanduser(f"~/Library/Preferences/{name}.plist"))
        except FileNotFoundError:
            pass

    def both(self, mode, spec_of, tag, **options):
        with futures.ThreadPoolExecutor(2) as pool:
            work = {v: pool.submit(self.probe, v, mode, spec_of(v), tag, **options) for v in VERSIONS}
            return {v: w.result() for v, w in work.items()}

    def measure(self, lines, workers=3):
        if not lines:
            return []

        def part(chunk):
            text = "".join(json.dumps(line) + "\n" for line in chunk)
            done = subprocess.run([self.path("before", "measure")], input=text, capture_output=True, text=True)
            return [json.loads(line) for line in done.stdout.splitlines()]

        # The largest photos take gigabytes to compare: one at a time, after the others.
        def heavy(line):
            source = line.get("source") or line.get("a") or ""
            return line["do"] == "pair" and os.path.exists(source) and os.path.getsize(source) > 15e6 and source.endswith((".jpg", ".png"))

        if workers > 1 and any(map(heavy, lines)):
            light = iter(self.measure([x for x in lines if not heavy(x)], workers))
            large = iter(self.measure([x for x in lines if heavy(x)], 1))
            return [next(large) if heavy(x) else next(light) for x in lines]
        chunks = [lines[i::workers] for i in range(workers)]
        with futures.ThreadPoolExecutor(workers) as pool:
            answers = list(pool.map(part, chunks))
        out = [None] * len(lines)
        for i, chunk in enumerate(answers):
            for j, answer in enumerate(chunk):
                out[i + j * workers] = answer
        return [answer or {"error": "measure stopped"} for answer in out]

    def inputs(self, kind):
        found = sorted(glob.glob(os.path.join(self.options.inputs, kind, "*", "input.*")))
        found = [(os.path.basename(os.path.dirname(f)), os.path.realpath(f)) for f in found if not f.endswith(".part")]
        only = self.options.files.split(",") if self.options.files and kind != "scans" else []
        return [f for f in found if f[0] in only] or found

    def facts(self, files):
        """Size as seen (turned upright), orientation, frames and the rest of each file."""
        facts = {}
        for (name, _), info in zip(files, self.measure([{"do": "info", "a": f} for _, f in files])):
            if info.get("orientation", 1) >= 5:
                info["width"], info["height"] = info["height"], info["width"]
            facts[name] = info
        return facts

    def shots(self):
        """Real macOS screenshots of the probe's own window, taken once."""
        folder = self.path("shots", "")
        wanted = [(f"shot-{i + 1}", 1280, 800) for i in range(8)] + [("shot-5k-1", 2560, 1440), ("shot-5k-2", 2560, 1440)]
        photos = self.inputs("photos")
        spec = [dict(id=i, width=w, height=h, picture=photos[n % len(photos)][1], output=f"{folder}{i}.png") for n, (i, w, h) in enumerate(wanted)]
        if not all(os.path.exists(s["output"]) for s in spec):
            self.probe("before", "shots", spec, "shots")
        return [(s["id"], s["output"]) for s in spec if os.path.exists(s["output"]) and os.path.getsize(s["output"]) > 0]


def pick(value, by):
    """The same choice for the same name on every run."""
    return int(hashlib.sha256(by.encode()).hexdigest(), 16) % value


# ---------------------------------------------------------------- crop and resize (#131)

def crop_jobs(name, info):
    """What is asked of one picture, and the part of the picture each answer should show."""
    w, h = info["width"], info["height"]

    def centred(ratio):
        cw, ch = (w, round(w / ratio)) if w / h < ratio else (round(h * ratio), h)
        return [(w - cw) // 2, (h - ch) // 2, cw, ch]

    rect = [w * 11 // 100, h * 23 // 100, w * 37 // 100 | 1, h * 41 // 100]
    ops = {
        "1000x1000": (dict(crop=dict(width=1000, height=1000)), centred(1)),
        "16:9": (dict(crop=dict(ratio="16:9")), centred(16 / 9)),
        "4:5 smart": (dict(crop=dict(ratio="4:5", smart=True)), None),
        "800x600 smart": (dict(crop=dict(width=800, height=600, smart=True)), None),
        "off-centre": (dict(crop=dict(rect=rect)), rect),
        "off-centre to 640": (dict(crop=dict(rect=rect, width=640)), rect),
        "half": (dict(downscale=0.5), [0, 0, w, h]),
        "long edge 1600": (dict(crop=dict(longEdge=1600)), [0, 0, w, h]),
    }
    if info["frames"] > 1:
        plan = [(op, f, True) for op in ("half", "off-centre", "off-centre to 640", "1000x1000", "16:9") for f in (None, "gif" if op == "half" else None)]
        plan = list(dict.fromkeys(plan))
    else:
        names = list(ops)
        turn = pick(len(names), name)
        plan = [(op, None, True) for op in names]
        plan += [(names[(turn + i) % len(names)], f, True) for i, f in enumerate(("webp", "avif", "png", "webp", "avif"))]
        plan += [(names[(turn + 3 + i) % len(names)], f, False) for i, f in enumerate((None, "webp", "avif", None, "png"))]
    return [dict(label=f"{op} {f or 'own format'} {'stripped' if strip else 'kept'}", strip=strip, format=f, region=ops[op][1], **ops[op][0]) for op, f, strip in plan]


def section_crop(lab):
    files = lab.inputs("photos") + moving(lab) + lab.shots()[:3] + turned(lab)
    facts, jobs = lab.facts(files), []
    for name, path in files:
        for index, job in enumerate(crop_jobs(name, facts[name])):
            jobs.append(dict(job, name=name, id=f"{name}#{index}", source=path))

    def spec(version):
        os.makedirs(lab.path("crop", version, ""), exist_ok=True)
        return [dict({k: v for k, v in j.items() if v is not None and k != "region"}, output=lab.path("crop", version, j["id"].replace("#", "-") + ".%e")) for j in jobs]

    done = lab.both("jobs", spec, "crop", at_once=2)
    compare_crops(lab, "crop", jobs, facts, done)


def moving(lab):
    """The animations, and an opaque WebP of each GIF: few of those are openly licensed."""
    files = lab.inputs("animations")
    for name, path in list(files):
        if path.endswith(".gif") and shutil.which("gif2webp"):
            made = lab.path("made", name + "-as.webp")
            if not os.path.exists(made):
                subprocess.run(["gif2webp", "-quiet", "-lossy", "-q", "80", path, "-o", made], check=True)
            files.append((name + "-as-webp", made))
    return files


def turned(lab):
    """All of 3, 6 and 8 for certain: one upright photo marked as turned, when exiftool is here."""
    out = []
    if not shutil.which("exiftool"):
        return out
    photo = next(((n, f) for n, f in lab.inputs("photos") if 1e6 < os.path.getsize(f) < 5e6), None)
    for mark in (2, 3, 5, 6, 7, 8) if photo else ():
        path = lab.path("turned", f"turned-{mark}.jpg")
        if not os.path.exists(path):
            shutil.copy(photo[1], path)
            subprocess.run(["exiftool", "-q", "-overwrite_original", "-n", f"-Orientation={mark}", path], check=True)
        out.append((f"turned-{mark}", path))
    return out


def compare_crops(lab, section, jobs, facts, done):
    for v in VERSIONS:
        if not isinstance(done[v], list):
            return record(section, v, "run", "fail", done[v])
    answers = {v: {r["id"]: r for r in done[v]} for v in VERSIONS}
    pairs, same = [], 0
    for job in jobs:
        a, b = (answers[v].get(job["id"], {"error": "no answer"}) for v in VERSIONS)
        label = f"{job['name']} · {job['label']}"
        if "error" in a or "error" in b:
            if ("error" in a) and ("error" in b):
                record(section, label, "same outcome", "pass" if a["error"] == b["error"] else "note", b["error"][:160])
            else:
                record(section, label, "same outcome", "note" if "error" in a else "fail", f"before: {a.get('error', 'made')[:120]} / candidate: {b.get('error', 'made')[:120]}")
            continue
        if a["sha"] == b["sha"]:
            same += 1
        pairs.append((job, label, a, b))
    lines = [dict(do="pair", a=a["output"], b=b["output"], same=a["sha"] == b["sha"], source=job["source"] if job["region"] else None, region=job["region"]) for job, _, a, b in pairs]
    for (job, label, a, b), m in zip(pairs, lab.measure(lines)):
        source = facts[job["name"]]
        ia, ib = m.get("infoA", {}), m.get("infoB", {})
        if ("ab" not in m and a["sha"] != b["sha"]) or not ib.get("readable"):
            record(section, label, "decodes", "fail", m)
            continue
        size = (ib["width"], ib["height"])
        judge(section, label, "size", (ia["width"], ia["height"]) == size and ib["orientation"] == ia["orientation"], f"{ia['width']}x{ia['height']} / {size[0]}x{size[1]}")
        ab = m.get("ab", {})
        if a["sha"] == b["sha"]:
            record(section, label, "picture", "pass", "byte-identical")
        elif "a" in m and "b" in m:
            lost, ssim = m["a"]["psnr"] - m["b"]["psnr"], m["a"]["ssim"] - m["b"]["ssim"]
            fine = lost < 0.3 and ssim < 0.003
            # Said, not failed: results 40 dB or more from each other, which nobody tells apart; and
            # up to half a decibel for turned photos. Their source is read here by Apple's decoder,
            # which the older way also used: read with libjpeg, the newer way comes out ahead.
            close = ssim < 0.003 and (ab.get("psnr", 0) > 40 or source["orientation"] != 1 and lost < 0.5)
            record(section, label, "picture", "pass" if fine else "note" if close else "fail", f"to each other {ab.get('psnr', 0):.1f} dB, against the source {m['a']['psnr']:.2f} / {m['b']['psnr']:.2f} dB, SSIM {m['a']['ssim']:.4f} / {m['b']['ssim']:.4f}")
        else:
            judge(section, label, "picture", ab.get("psnr", 0) > 30, f"to each other {ab.get('psnr', 0):.1f} dB")
        if ab.get("shift"):
            # How much further from the source's colours than before; without a region, from the other's.
            drift = [abs(y) - abs(x) for x, y in zip(m["a"]["shift"], m["b"]["shift"])] if "a" in m and "b" in m else [abs(x) for x in ab["shift"]]
            record(section, label, "colour", "pass" if max(drift) < 1 else "note" if ab["psnr"] > 40 else "fail", f"mean shift {max(drift):+.2f} of 255, profile {ia['profile']!r} / {ib['profile']!r}")
        if job["strip"]:
            judge(section, label, "metadata gone", not (ib["date"] or ib["model"] or ib["gps"] or ib.get("thumbnail")), f"{ib['date']} {ib['model']} gps={ib['gps']} thumbnail={ib.get('thumbnail')}")
        else:
            # What the older version kept is what counts: not every format can carry everything.
            judge(section, label, "metadata kept", all(ib[k] == ia[k] for k in ("date", "model", "gps")), f"date {source['date']!r}: {ia['date']!r} / {ib['date']!r}")
            if ib.get("thumbnail"):
                judge(section, label, "no picture of what was cut", bool(ia.get("thumbnail")), f"thumbnail {ib['thumbnail']}")
        for key in ("dpi", "profile", "gainMap", "hasAlpha"):
            if ia[key] != ib[key]:
                record(section, label, key, "note", f"{ia[key]} / {ib[key]}")
        if source["frames"] > 1:
            judge(section, label, "duration", abs(ib.get("duration", 0) - source["duration"]) < abs(ia.get("duration", 0) - source["duration"]) + 0.011 and ib.get("loop") == ia.get("loop"),
                  f"source {source['duration']:.3f} s, {ia.get('duration', 0):.3f} / {ib.get('duration', 0):.3f} s, frames {source['frames']}: {ia['frames']} / {ib['frames']}, loop {ia.get('loop')} / {ib.get('loop')}")
            judge(section, label, "frames", ib["frames"] >= ia["frames"] or ib["frames"] == source["frames"], f"{source['frames']}: {ia['frames']} / {ib['frames']}")
        if b["bytes"] > a["bytes"] * 1.03 + 500:
            record(section, label, "larger file", "note", f"{a['bytes']} / {b['bytes']} bytes (+{100 * (b['bytes'] / a['bytes'] - 1):.0f} %)")
    record(section, "all", "byte-identical", "note", f"{same} of {len(pairs)}")


# ---------------------------------------------------------------- fit under a size (#132)

SIZES = {"100 KB": 100_000, "500 KB": 500_000, "1 MB": 1_000_000, "2 MB": 2_000_000}


def section_fit(lab):
    files = lab.inputs("photos") + lab.shots()
    facts, jobs = lab.facts(files), []
    webp = [f for i, f in enumerate(files) if i % 4 == 0 and facts[f[0]]["width"] * facts[f[0]]["height"] < 26e6][:14] + files[-2:]
    for name, path in files:
        for size, limit in SIZES.items():
            jobs.append(dict(name=name, id=f"{name}#j{limit}", source=path, under=limit, format="jpeg", label=f"JPEG {size}"))
    for name, path in webp:
        for size, limit in SIZES.items():
            jobs.append(dict(name=name, id=f"{name}#w{limit}", source=path, under=limit, format="webp", label=f"WebP {size}"))

    def spec(version):
        os.makedirs(lab.path("fit", version, ""), exist_ok=True)
        return [dict(j, output=lab.path("fit", version, j["id"].replace("#", "-") + ".%e")) for j in jobs]

    done = lab.both("jobs", spec, "fit", limit=5400, at_once=2)
    for v in VERSIONS:
        if not isinstance(done[v], list):
            return record("fit", v, "run", "fail", done[v])
    answers = {v: {r["id"]: r for r in done[v]} for v in VERSIONS}
    pairs = []
    for job in jobs:
        a, b = (answers[v].get(job["id"], {"error": "no answer"}) for v in VERSIONS)
        label = f"{job['name']} · {job['label']}"
        if "error" in b:
            judge("fit", label, "still fits", "error" in a, f"before: {a.get('error', 'fitted')[:100]} / candidate: {b['error'][:100]}")
            continue
        judge("fit", label, "under the limit", b["bytes"] <= job["under"], f"{b['bytes']} of {job['under']} bytes")
        if "error" in a:
            record("fit", label, "still fits", "note", f"before: {a['error'][:100]}")
            continue
        pairs.append((job, label, a, b))
    lines = [dict(do="pair", a=a["output"], b=b["output"], source=job["source"], same=a["sha"] == b["sha"], halve=True) for job, _, a, b in pairs]
    gaps, smaller = [], []
    for (job, label, a, b), m in zip(pairs, lab.measure(lines)):
        if ("b" not in m and a["sha"] != b["sha"]) or not m.get("infoB", {}).get("readable"):
            record("fit", label, "decodes", "fail", m)
            continue
        ia, ib = m["infoA"], m["infoB"]
        judge("fit", label, "same size in pixels", (ib["width"], ib["height"]) >= (ia["width"], ia["height"]), f"{ia['width']}x{ia['height']} / {ib['width']}x{ib['height']}")
        if a["sha"] == b["sha"]:
            record("fit", label, "quality", "pass", "byte-identical")
            gaps.append(0)
            smaller.append(1)
            continue
        gap = m["a"]["ssim"] - m["b"]["ssim"] if "a" in m else 0
        gaps.append(gap)
        smaller.append(b["bytes"] / a["bytes"])
        judge("fit", label, "quality", gap < 0.004 and m.get("a", m["b"])["psnr"] - m["b"]["psnr"] < 0.35, f"SSIM {m.get('a', m['b'])['ssim']:.4f} / {m['b']['ssim']:.4f}, {m.get('a', m['b'])['psnr']:.2f} / {m['b']['psnr']:.2f} dB, {a['bytes']} / {b['bytes']} bytes")
    if gaps:
        record("fit", "all", "quality lost (SSIM)", "note", f"worst {max(gaps):.4f}, median {statistics.median(gaps):.5f}; size of the file {min(smaller):.2f} to {max(smaller):.2f} times, median {statistics.median(smaller):.3f}")

    # Two more decoders, neither Apple's nor the engine's own process. The bundled ffmpeg reads no
    # WebP, so those need one from the PATH that does.
    bundled, other_ffmpeg = os.path.join(lab.checkout["candidate"], "Binaries", "ffmpeg"), shutil.which("ffmpeg")
    if other_ffmpeg and " webp " not in subprocess.run([other_ffmpeg, "-hide_banner", "-decoders"], capture_output=True, text=True).stdout:
        other_ffmpeg = None
    if not other_ffmpeg and any(job["format"] == "webp" for job, *_ in pairs):
        record("fit", "WebP", "decodes in ffmpeg", "note", "not checked: no ffmpeg with a WebP decoder on the PATH")

    def decode(item):
        job, label, _, b = item
        other = ("djpeg", ["-outfile", "/dev/null"]) if job["format"] == "jpeg" else ("dwebp", ["-quiet", "-o", "/dev/null"])
        ffmpeg = bundled if job["format"] == "jpeg" else other_ffmpeg
        found = [("ffmpeg", subprocess.run([ffmpeg, "-v", "error", "-xerror", "-i", b["output"], "-f", "null", "-"], capture_output=True, text=True))] if ffmpeg else []
        if shutil.which(other[0]):
            command = [other[0], *other[1], b["output"]]
            found.append((other[0], subprocess.run(command, capture_output=True, text=True)))
        return label, found

    with futures.ThreadPoolExecutor(3) as pool:
        for label, found in pool.map(decode, pairs):
            for tool, result in found:
                judge("fit", label, f"decodes in {tool}", result.returncode == 0 and not result.stderr.strip(), result.stderr.strip()[:160])


# ---------------------------------------------------------------- scanned PDFs (#135)

PDF_SETTINGS = {"default": {}, "150 dpi": dict(dpi=150), "72 dpi": dict(dpi=72), "aggressive": dict(aggressive=True)}


def scans(lab):
    files = lab.inputs("scans")
    # Fax-coded and grey JPEG scans are rare in the archives: made from two of the real ones.
    if shutil.which("gs"):
        for name, source, arguments in (
            ("made-fax", "scan-05", ["-dLastPage=40", "-dMonoImageFilter=/CCITTFaxEncode", "-dEncodeMonoImages=true", "-dDownsampleMonoImages=false"]),
            ("made-flate", "scan-05", ["-dLastPage=20", "-dMonoImageFilter=/FlateEncode", "-dDownsampleMonoImages=false"]),
            ("made-grey", "scan-16", ["-dLastPage=60", "-sColorConversionStrategy=Gray", "-dProcessColorModel=/DeviceGray", "-dDownsampleGrayImages=false"]),
        ):
            origin, path = dict(files).get(source), lab.path("made", name + ".pdf")
            if origin and not os.path.exists(path):
                subprocess.run(["gs", "-q", "-dSAFER", "-dBATCH", "-dNOPAUSE", "-sDEVICE=pdfwrite", *arguments, "-o", path, origin], check=True, stderr=subprocess.DEVNULL)
            if os.path.exists(path):
                files.append((name, path))
    return files


def section_pdf(lab):
    files = scans(lab)
    if lab.options.files:
        files = [f for f in files if f[0] in lab.options.files.split(",")]
    lines, about = [], []
    for name, path in files:
        for setting, values in PDF_SETTINGS.items():
            label = f"{name} · {setting}"

            def spec(version):
                return [dict(values, id="x", source=path, output=lab.path("pdf", version, f"{name}-{setting.replace(' ', '')}.pdf"))]

            got = {v: (r[0] if isinstance(r, list) else r) for v, r in lab.both("jobs", spec, f"pdf-{name}-{setting.replace(' ', '')}", limit=900).items()}
            a, b = got["before"], got["candidate"]
            judge("pdf", label, "ends in time", not b.get("hang") and "crash" not in b, f"{b.get('ms', 0) / 1000:.1f} s" if "ms" in b else b)
            if "ms" not in b:
                continue
            shown = [f"{x['ms'] / 1000:.1f} s, {x['enginePeak'] / 1e6:.0f} MB" if "ms" in x else "hang" for x in (a, b)]
            judge("pdf", label, "memory", b["enginePeak"] < 1.0e9, " / ".join(shown))
            if "error" in b:
                record("pdf", label, "same outcome", "pass" if a.get("error") == b["error"] else ("note" if "error" in a or a.get("hang") else "fail"), f"before: {a.get('error', 'made')[:120]} / candidate: {b['error'][:120]}")
                continue
            if "sha" in a:
                judge("pdf", label, "byte-identical", a["sha"] == b["sha"], f"{a['bytes']} / {b['bytes']} bytes")
            else:
                record("pdf", label, "byte-identical", "note", f"before: {a.get('error', 'hang')[:120]}; candidate {os.path.getsize(path)} to {b['bytes']} bytes")
            about.append((label, name, setting, a.get("sha") == b["sha"]))
            lines.append(dict(do="pdf", b=b["output"], source=path, pages=[], dpi=100))
    counts = lab.measure(lines)
    for line, m in zip(lines, counts):
        total = m.get("count", 0)
        # Four pages closely and, at the default setting, every page small.
        line["pages"] = sorted({1, max(1, total // 3), max(1, 2 * total // 3), total})
    every = [dict(line, pages=list(range(1, m.get("count", 0) + 1)) if about[i][2] == "default" else [], dpi=30) for i, (line, m) in enumerate(zip(lines, counts))]
    for (label, name, setting, same), close, all_pages in zip(about, lab.measure(lines), lab.measure(every)):
        judge("pdf", label, "same number of pages", bool(close.get("count")) and close.get("count") == close.get("sourceCount"), f"{close.get('sourceCount')} / {close.get('count')}")
        floor = 24 if setting in ("72 dpi", "aggressive") else 28
        for kind, answer, least in (("close look", close, floor), ("every page", all_pages, floor)):
            pages = answer.get("pages", [])
            if kind == "every page" and setting != "default":
                continue
            bad = [p["page"] for p in pages if "error" in p or p["colours"] == 1 and p.get("sourceColours", 1) > 2 or p.get("b", {}).get("psnr", 0) < least]
            worst = min((p.get("b", {}).get("psnr", 0) for p in pages), default=0)
            # The older version's very bytes: whatever Apple's renderer makes of them is not new.
            record("pdf", label, kind, "pass" if pages and not bad else "note" if pages and same else "fail", f"{len(pages)} pages, lowest {worst:.1f} dB against the source" + (f", pages {bad[:8]}" if bad else ""))


def section_pdfspeed(lab):
    """Each scan at each setting, one version at a time, in turns: is any slower than before?"""
    files = [f for f in scans(lab) if not lab.options.files or f[0] in lab.options.files.split(",")]
    for name, path in files:
        for setting, values in PDF_SETTINGS.items():
            times = {v: [] for v in VERSIONS}
            for turn in range(5):
                for v in VERSIONS if turn % 2 == 0 else VERSIONS[::-1]:
                    r = lab.probe(v, "jobs", [dict(values, id="x", source=path, output=lab.path("speed", v, "x.pdf"))], "pdfspeed", limit=900)
                    if isinstance(r, list) and "error" not in r[0]:
                        times[v].append(r[0]["ms"] / 1000)
            a, b = times["before"], times["candidate"]
            if a and b:
                ratio = statistics.median(b) / statistics.median(a)
                record("pdfspeed", f"{name} · {setting}", "not slower", "pass" if ratio < 1.15 else "note",
                       f"{statistics.median(a):.2f} ({min(a):.2f}-{max(a):.2f}) / {statistics.median(b):.2f} ({min(b):.2f}-{max(b):.2f}) s, {1 / ratio:.2f}x")


def section_pdfrepeat(lab):
    """The largest scan, the largest JPEG one of 100 pages and a JPEG 2000 book, five times each: the same bytes, no hang."""
    wanted = lab.options.files.split(",") if lab.options.files else ["scan-09", "scan-02", "scan-11"]
    for name, path in scans(lab):
        if name not in wanted:
            continue
        spec = [dict(id="x", source=path, output=lab.path("pdf", "candidate", "repeat.pdf"))]
        got = []
        for turn in range(5):
            r = lab.probe("candidate", "jobs", spec, f"repeat-{turn}", limit=900)
            got.append(r[0] if isinstance(r, list) else r)
        good = all("ms" in r for r in got) and len({r.get("sha", r.get("error")) for r in got}) == 1
        judge("pdf", f"{name} · five times", "same each time, no hang", good, ", ".join(f"{r['ms'] / 1000:.1f} s {r['enginePeak'] / 1e6:.0f} MB" if "ms" in r else str(r) for r in got) + f"; {got[0].get('error', 'made')}")


# ---------------------------------------------------------------- screenshots in a watched folder (#128)

def section_watch(lab):
    shots = lab.shots()
    small, large = [p for n, p in shots if "5k" not in n], [p for n, p in shots if "5k" in n]
    if len(small) < 5:
        return record("watch", "all", "run", "fail", "no screenshots could be taken: screencapture needs permission")
    count = 0
    scenarios, sources = [], {}

    def named():
        nonlocal count
        count += 1
        return f"Screenshot 2026-12-28 at 10.{count // 60:02d}.{count % 60:02d}.png"

    def several(title, gap, paths, op="shoot", restore=True):
        steps = [dict(at=i * gap, op=op, src=p, name=named()) for i, p in enumerate(paths)]
        sources[title] = {s["name"]: [s.get("src")] for s in steps}
        scenarios.append(dict(name=title, restore=restore, steps=steps))

    several("one", 0, small[:1])
    for gap in (0.1, 0.5, 2):
        several(f"three, {gap} s apart", gap, small[1:4])
    several("one of 5K", 0, large[:1])
    several("two of 5K, 0.5 s apart", 0.5, large[:2])
    several("five, 0.1 s apart (over the limit of 4)", 0.1, small[:5], restore=False)
    several("a slow writer", 0, small[4:5], op="slow")
    for turn in range(3):
        several(f"screencapture itself, {turn + 1}", 0, [None], op="capture")
    for op, gaps in (("replace", (0.03, 0.06, 0.09, 0.12, 0.15, 0.2, 0.3, 0.5, 1, 1.8, 2.5)), ("edit", (0.12, 0.2, 0.3, 0.6, 1.2, 2.2, 3.5))):
        for gap in gaps:
            for size, (one, two) in (("", small[5:7]), *((("5K ", large[:2]),) if gap in (0.12, 0.3, 0.6) else ())):
                name = named()
                title = f"{size}{'replaced' if op == 'replace' else 'edited as Preview does'} after {gap} s"
                scenarios.append(dict(name=title, steps=[dict(at=0, op="shoot", src=one, name=name), dict(at=gap, op=op, src=two, name=name)]))
                sources[title] = {name: [one, two]}

    def spec(version):
        folder = lab.path("watched-" + version, "")
        shutil.rmtree(folder, ignore_errors=True)
        os.makedirs(folder)
        return dict(folder=folder.rstrip("/"), picture=lab.inputs("photos")[0][1], scenarios=scenarios)

    done = {}
    with futures.ThreadPoolExecutor(2) as pool:
        work = {v: pool.submit(lab.probe, v, "watch", spec(v), "watch", extra=["-location", lab.path("watched-" + v, "").rstrip("/")]) for v in VERSIONS}
        done = {v: w.result() for v, w in work.items()}
    hashes = {p: sha256(p) for _, p in shots}
    state = {}
    for v in VERSIONS:
        if "scenarios" not in done[v]:
            return record("watch", v, "run", "fail", done[v])
        for scenario in done[v]["scenarios"]:
            title, plain = scenario["name"], len(next(iter(sources[scenario["name"]].values()))) == 1
            for f in scenario["files"]:
                want = sources[title][f["name"]]
                known = [hashes.get(p) for p in want]
                if plain:
                    original = known[0] or (f["backups"] or [None])[0]
                    ok = f["jobs"] == 1 and f["backups"] == [original] and f["sha"] not in ("gone", original)
                    left = f["jobs"] == 0 and not f["backups"] and f["sha"] == original
                    state[v, title, f["name"]] = dict(kind="optimised once" if ok else "left alone" if left else "wrong", undone=f.get("restored") == original, ms=f.get("ms"), f=f, events=scenario["events"] + scenario["strays"])
                else:
                    newest, older = known[1], known[0]
                    lost = f["sha"] != newest and newest not in f["backups"]
                    state[v, title, f["name"]] = dict(kind="newest lost" if lost else "newest as it came" if f["sha"] == newest else "newest in the backup", jobs=f["jobs"], f=f, events=scenario["events"] + scenario["strays"])
    # Which picture shows in the end, when it is neither input byte for byte.
    asks, keys = [], []
    for (v, title, name), s in state.items():
        want = sources[title][name]
        if len(want) == 2 and s["kind"] == "newest in the backup":
            for p in want:
                asks.append(dict(do="pair", a=p, b=os.path.join(lab.path("watched-" + v, ""), name)))
            keys.append((v, title, name))
    seen = lab.measure(asks)
    for i, key in enumerate(keys):
        old, new = (seen[2 * i + k].get("ab", {}).get("psnr", 0) for k in (0, 1))
        state[key]["kind"] = "newest, optimised" if new > old else "OLDER picture shown, newest in the backup"
    for (v, title, name), s in state.items():
        if v != "candidate":
            continue
        was = state.get(("before", title, name), {})
        detail = f"before: {was.get('kind')} / candidate: {s['kind']}"
        if s["events"]:
            record("watch", f"{title} · {name}", "clean", "fail", s["events"])
        if "undone" in s:
            limit = "over the limit" in title
            good = s["kind"] == "optimised once" or limit and s["kind"] == "left alone"
            judge("watch", f"{title} · {name}", "optimised once", good, detail + (f"; {was['ms']:.0f} / {s['ms']:.0f} ms" if was.get("ms") and s.get("ms") else "") + ("" if good else f" {s['f']}"))
            if not limit:
                judge("watch", f"{title} · {name}", "undo gives the original bytes", s["undone"])
        else:
            bad = s["kind"] == "newest lost"
            older = s["kind"].startswith("OLDER")
            record("watch", title, "newest file is safe", "fail" if bad else "note" if older or s["jobs"] > 2 else "pass", detail + f", jobs {was.get('jobs')} / {s['jobs']}")


# ---------------------------------------------------------------- the batch window (#126)

def batch_files(lab, count, version):
    """`count` real files in a new folder: the originals for 50, small real parts of them for 1,000."""
    folder = lab.path(f"batch-{count}-{version}", "")
    shutil.rmtree(folder, ignore_errors=True)
    os.makedirs(folder)
    pool = lab.path(f"batch-pool-{count}", "")
    if not os.path.exists(pool + "ready"):
        os.makedirs(pool, exist_ok=True)
        photos, shots, moving, scanned = lab.inputs("photos"), lab.shots(), lab.inputs("animations"), lab.inputs("scans")
        photos = [p for p in photos if os.path.getsize(p[1]) < 9e6]
        moving = sorted(moving, key=lambda f: os.path.getsize(f[1]))
        if count == 1:
            shutil.copy(shots[0][1], pool + "one.png")
        elif count <= 50:
            chosen = photos[:30] + shots[:7] + moving[:7]
            for name, path in chosen:
                shutil.copy(path, pool + name + os.path.splitext(path)[1])
            small = sorted(scanned, key=lambda f: os.path.getsize(f[1]))[:4]
            for name, path in small:
                shutil.copy(path, pool + name + ".pdf")
        else:
            dice, lines = random.Random(7), []
            for i in range(count - 60):
                source = photos[i % len(photos)][1] if i % 3 else shots[i % len(shots)][1]
                lines.append(dict(do="make", a=source, out=f"{pool}part-{i:04d}{'.jpg' if i % 3 else '.png'}", width=dice.randint(220, 760),
                                  region=[dice.random() * 0.5, dice.random() * 0.5, 0.2 + dice.random() * 0.3, 0.2 + dice.random() * 0.3]))
            for i in range(20):
                lines.append(dict(do="make", a=scanned[i % len(scanned)][1], page=2 + i, out=f"{pool}page-{i:02d}.pdf"))
            lab.measure(lines)
            for i in range(30):
                shutil.copy(moving[i % 5][1], f"{pool}moving-{i:02d}{os.path.splitext(moving[i % 5][1])[1]}")
        open(pool + "ready", "w").close()
    for f in sorted(os.listdir(pool)):
        if f != "ready":
            shutil.copy(pool + f, folder + f)
    repairs = {}
    if count > 1:
        good = [f for f in sorted(os.listdir(folder)) if f.endswith(".jpg")][:10 if count > 50 else 2]
        os.makedirs(folder + "good", exist_ok=True)
        for f in good:  # damaged now, whole again before Retry All Failed
            os.rename(folder + f, folder + "good/" + f)
            with open(folder + f, "wb") as handle:
                handle.write(b"\xff\xd8\xff" + os.urandom(3000))
            repairs[folder + f] = folder + "good/" + f
    return dict(files=[folder + f for f in sorted(os.listdir(folder)) if f != "good"], repairs=repairs)


def plain(text):
    return re.sub(r"[^a-z0-9]", "", text.lower().replace("o", "0").replace("l", "1").replace("i", "1"))


def section_batch(lab):
    for count in (1, 50, 1000):
        specs = {v: dict(batch_files(lab, count, v), pictures=lab.path("pictures", f"batch-{count}-{v}")) for v in VERSIONS}
        done = {v: lab.probe(v, "batch", specs[v], f"batch-{count}", limit=1500) for v in VERSIONS}
        a, b = done["before"], done["candidate"]
        name = f"{count} files"
        if "finished" not in b or "finished" not in a:
            record("batch", name, "run", "fail", f"{a if 'finished' not in a else ''} {b if 'finished' not in b else ''}")
            continue
        judge("batch", name, "finishes", b["finished"], f"{a['seconds']:.1f} / {b['seconds']:.1f} s")
        if count == 1:
            judge("batch", name, "same result, no window", a["bytes"] == b["bytes"] and a["windowOpened"] == b["windowOpened"], f"{a['bytes']} / {b['bytes']} bytes")
            continue
        for key, title in (("heldWhilePaused", "pause holds"), ("wentOnWhileClosed", "goes on while closed")):
            judge("batch", name, title, b[key])
        judge("batch", name, "the window says paused", "paused" in b["seenPaused"].lower(), b["seenPaused"][:120])
        judge("batch", name, "originals back, byte for byte", not b["notRestored"] and not b["restoreErrors"], f"{b['notRestored'][:4]} {b['restoreErrors'][:2]}")
        older = {c["moment"]: c for c in a["checks"]}
        for c in b["checks"]:
            where, was = f"{name} · {c['moment']}", older[c["moment"]]
            judge("batch", where, "rows", c["rows"] == len(specs["candidate"]["files"]))
            if c["running"] == 0:
                judge("batch", where, "figures are the sum of the files on disk", c["batchBefore"] == c["diskBefore"] and c["batchAfter"] == c["diskAfter"] == c["rowsAfter"], f"{c['diskBefore']} to {c['diskAfter']} bytes, batch says {c['batchBefore']} to {c['batchAfter']}")
                judge("batch", where, "same as before", all(c[k] == was[k] for k in ("done", "unchanged", "failed", "restored", "cancelled", "batchBefore", "batchAfter")), f"{was['counts']} {was['batchAfter']} / {c['counts']} {c['batchAfter']}")
                judge("batch", where, "the window shows them", plain(c["title"]) in plain(c.get("seen", "")) and all(plain(part) in plain(c["seen"]) for part in c["counts"].split(" · ")), f"{c['title']} · {c['counts']} | seen: {c.get('seen')}")
            if "figuresCurrent" in c and c["moment"] != "paused":
                judge("batch", where, "the window is up to date", c["figuresCurrent"])
        record("batch", name, "main thread", "note", f"CPU {a['mainCPU']:.1f} / {b['mainCPU']:.1f} s, longest stall {a['worstStall'] * 1000:.0f} / {b['worstStall'] * 1000:.0f} ms, failed at first: {len(specs['candidate']['repairs'])}")
        if b["failures"]:
            record("batch", name, "failures left", "note", b["failures"][:4])


# ---------------------------------------------------------------- speed

def section_speed(lab):
    files = lab.inputs("photos") + turned(lab)
    facts = lab.facts(files)
    twelve = lambda n: 11e6 < facts[n]["width"] * facts[n]["height"] < 13.5e6
    upright = next((f for f in files if twelve(f[0]) and facts[f[0]]["orientation"] == 1 and os.path.getsize(f[1]) > 2.5e6), files[0])
    turnedone = next((f for f in files if twelve(f[0]) and facts[f[0]]["orientation"] in (6, 8) and not facts[f[0]].get("gainMap")), files[-1])
    # Photos with an HDR gain map and GIFs take other paths, the same in both versions.
    moving = sorted([f for f in lab.inputs("animations") if f[1].endswith(".webp")], key=lambda f: os.path.getsize(f[1]))
    scan = dict(scans(lab)).get("scan-16")
    cases = {
        "crop: turned photo, half size": dict(source=turnedone[1], downscale=0.5, strip=True),
        "crop: photo to 1000x1000": dict(source=upright[1], crop=dict(width=1000, height=1000), strip=True),
        "crop: animation, half size": dict(source=moving[len(moving) // 2][1], downscale=0.5),
        "fit: photo to 1 MB": dict(source=upright[1], under=1_000_000, format="jpeg"),
        "pdf: 120 colour pages": dict(source=scan, repeat=1),
    }
    times = collections.defaultdict(list)
    for turn in range(5):
        for case, job in cases.items():
            if not job["source"]:
                continue
            for v in VERSIONS if turn % 2 == 0 else VERSIONS[::-1]:
                # The first of each process starts the engine: not counted, but for the long PDF.
                n = job.get("repeat", 3)
                spec = [dict({k: x for k, x in job.items() if k != "repeat"}, id=str(i), output=lab.path("speed", v, f"{i}.%e")) for i in range(n)]
                r = lab.probe(v, "jobs", spec, "speed", limit=600)
                times[case, v] += [x["ms"] for x in r[1 if n > 1 else 0:] if "error" not in x] if isinstance(r, list) else []
    shots = lab.shots()[:3]
    for turn in range(3):
        for v in VERSIONS:
            folder = lab.path("speed-watched-" + v, "")
            shutil.rmtree(folder, ignore_errors=True)
            os.makedirs(folder)
            spec = dict(folder=folder.rstrip("/"), scenarios=[dict(name=str(i), quiet=3.5, steps=[dict(at=0, op="shoot", src=p, name=f"Screenshot {turn}{i}.png")]) for i, (_, p) in enumerate(shots)])
            r = lab.probe(v, "watch", spec, "speed-watch", extra=["-location", folder.rstrip("/")])
            times["watch: screenshot to result", v] += [f["ms"] for s in r.get("scenarios", []) for f in s["files"] if "ms" in f]
    for turn in range(3):
        for v in VERSIONS:
            spec = batch_files(lab, 1000, v)
            r = lab.probe(v, "batch", dict(files=[f for f in spec["files"] if f not in spec["repairs"]][:200], plain=True), "speed-batch")
            if "seconds" in r:
                times["batch: 200 small files", v].append(r["seconds"] * 1000)
    for case in dict.fromkeys(c for c, _ in times):
        a, b = times[case, "before"], times[case, "candidate"]
        if not a or not b:
            record("speed", case, "faster", "fail", f"{len(a)} / {len(b)} runs worked")
            continue
        ma, mb = statistics.median(a), statistics.median(b)
        judge("speed", case, "faster", mb < ma, f"{ma:.0f} ({min(a):.0f}-{max(a):.0f}) / {mb:.0f} ({min(b):.0f}-{max(b):.0f}) ms, {ma / mb:.1f}x, {len(a)} runs each")


# ---------------------------------------------------------------- main

SECTIONS = {"crop": section_crop, "fit": section_fit, "pdf": section_pdf, "pdfrepeat": section_pdfrepeat, "pdfspeed": section_pdfspeed, "watch": section_watch, "batch": section_batch, "speed": section_speed}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for name in ("before", "candidate", "inputs", "out"):
        parser.add_argument(name)
    parser.add_argument("--only", default=",".join(s for s in SECTIONS if s != "pdfspeed"), help="sections, separated by commas")
    parser.add_argument("--files", default="", help="only these inputs, by name")
    parser.add_argument("--no-build", action="store_true", help="use the probes built by an earlier run")
    parser.add_argument("--reuse", action="store_true", help="judge again what an earlier run made (not for speed)")
    options = parser.parse_args()
    lab = Lab(options)
    if not options.no_build:
        lab.build()
    names = options.only.split(",")
    for name in names:
        started = time.time()
        SECTIONS[name](lab)
        print(f"{name}: {time.time() - started:.0f} s", flush=True)
    tag = "-".join(names) if len(names) < len(SECTIONS) - 1 else "all"
    if options.files:
        tag += "-" + options.files.replace(",", "+")
    with open(lab.path(f"results-{tag}.json"), "w") as handle:
        json.dump(rows, handle, indent=1, ensure_ascii=False)
    with open(lab.path(f"results-{tag}.tsv"), "w") as handle:
        for r in rows:
            handle.write("\t".join(r[k].replace("\t", " ").replace("\n", " ") for k in ("state", "section", "file", "check", "detail")) + "\n")
    print(f"\n{'section':10} {'check':44} {'pass':>5} {'note':>5} {'FAIL':>5}")
    table = collections.OrderedDict()
    for r in rows:
        table.setdefault((r["section"], r["check"]), collections.Counter())[r["state"]] += 1
    for (section, check), c in table.items():
        print(f"{section:10} {check:44} {c['pass']:5} {c['note']:5} {c['fail']:5}")
    failed = [r for r in rows if r["state"] == "fail"]
    print(f"\n{len(rows)} checks, {len(failed)} failed. Every one: {lab.path(f'results-{tag}.tsv')}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
