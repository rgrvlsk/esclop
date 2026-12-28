#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Downloads the public inputs of manifest.json, each into an empty folder of its own.

usage: fetch.py <inputs folder> [--record] [--only photos,scans,animations]

A file whose SHA-256 is not the manifest's is deleted and the run fails. --record writes the hash
of files that have none yet (when an entry is added). Nothing downloaded is ever executed.
"""
import argparse, concurrent.futures, hashlib, json, os, sys, time, urllib.parse, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
MANIFEST = os.path.join(HERE, "manifest.json")
# One connection to each host, and a pause after each file: the archives are shared.
PAUSE = 4
AGENT = {"User-Agent": "acceptance-inputs/1.0 (automated test)"}


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def fetch(entry, root):
    folder = os.path.join(root, entry["kind"], entry["id"])
    path = os.path.join(folder, "input." + entry["ext"])
    if not os.path.exists(path):
        os.makedirs(folder, exist_ok=True)
        error = None
        for attempt in range(6):
            try:
                request = urllib.request.Request(entry["url"], headers=AGENT)
                with urllib.request.urlopen(request, timeout=60) as reply, open(path + ".part", "wb") as out:
                    while block := reply.read(1 << 20):
                        out.write(block)
                os.replace(path + ".part", path)
                break
            except Exception as problem:  # the archives refuse bursts: wait and ask again
                error = problem
                asked = getattr(problem, "headers", None) and problem.headers.get("Retry-After")
                time.sleep(int(asked) + 5 if asked and asked.isdigit() else 20 * (attempt + 1))
        else:
            return entry, None, str(error)
        time.sleep(PAUSE)
    found = sha256(path)
    if entry.get("sha256") not in (None, found):
        os.remove(path)
        return entry, None, "SHA-256 differs from the manifest"
    return entry, found, None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("inputs")
    parser.add_argument("--record", action="store_true")
    parser.add_argument("--only", default="photos,scans,animations")
    parser.add_argument("--host", default="", help="only the files whose address contains this")
    options = parser.parse_args()
    manifest = json.load(open(MANIFEST))
    wanted = [e for e in manifest if e["kind"] in options.only.split(",") and options.host in e["url"]]
    hosts = {}
    for entry in wanted:
        hosts.setdefault(urllib.parse.urlparse(entry["url"]).netloc, []).append(entry)

    def host(entries):
        failed = 0
        for entry in entries:
            _, found, error = fetch(entry, options.inputs)
            if error:
                failed += 1
                print("FAIL", entry["id"], error[:120], flush=True)
            elif options.record:
                entry["sha256"] = found
        return failed

    with concurrent.futures.ThreadPoolExecutor(len(hosts) or 1) as pool:
        failed = sum(pool.map(host, hosts.values()))
    if options.record:
        json.dump(manifest, open(MANIFEST, "w"), indent=1, ensure_ascii=False)
    print(f"{len(wanted) - failed} of {len(wanted)} files ready")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
