#!/usr/bin/env python3
import subprocess
import json
import os
import sys
import threading
import concurrent.futures
import urllib.parse
import hashlib
import time

IMAGE_EXTENSIONS = {'.png', '.jpg', '.jpeg', '.webp', '.gif', '.bmp', '.svg', '.ico', '.tiff', '.tif', '.avif', '.jxl'}

def check_image_path(text):
    if not text:
        return None
    text = text.strip()
    candidates = []
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        if line.startswith("file://"):
            path = urllib.parse.unquote(urllib.parse.urlparse(line).path)
            candidates.append(path)
        elif line.startswith("/") or line.startswith("~"):
            candidates.append(os.path.expanduser(line))
    
    if "file://" in text:
        for part in text.split():
            if part.startswith("file://"):
                path = urllib.parse.unquote(urllib.parse.urlparse(part).path)
                candidates.append(path)

    for path in candidates:
        try:
            if os.path.isfile(path):
                ext = os.path.splitext(path)[1].lower()
                if ext in IMAGE_EXTENSIONS:
                    return path
        except Exception:
            pass
    return None

def cleanup_cache(all_lines, cache_dir):
    valid_ids = {line.split('\t', 1)[0] for line in all_lines[:100] if '\t' in line}
    try:
        for f in os.listdir(cache_dir):
            if f.endswith('.png'):
                iid = f.replace('.png', '')
                if iid not in valid_ids:
                    try:
                        os.remove(os.path.join(cache_dir, f))
                    except Exception:
                        pass
    except Exception:
        pass

def decode_image(iid, img_path):
    if not os.path.exists(img_path):
        try:
            with open(img_path, "wb") as f:
                subprocess.run(["cliphist", "decode", iid], stdout=f, check=True)
        except Exception:
            if os.path.exists(img_path):
                os.remove(img_path)

# ── Pins ──────────────────────────────────────────────────────────────
# Pins keep their own copy of the content (text, or the image file) in the
# state directory, so they survive cliphist trimming its history and never
# depend on a cliphist id staying valid.

SEARCH_CAP = 2000       # characters of each text kept for searching
PREVIEW_CAP = 300


def state_dir():
    base = os.environ.get("QS_STATE_DIR", os.path.expanduser("~/.local/state/ghost"))
    d = os.path.join(base, "clipboard")
    os.makedirs(os.path.join(d, "pins"), exist_ok=True)
    return d


def write_json(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f)
    os.replace(tmp, path)


def load_pins(cache_dir):
    path = os.path.join(state_dir(), "pins.json")
    if os.path.exists(path):
        try:
            with open(path) as f:
                return json.load(f)
        except Exception:
            return []
    return migrate_pins(cache_dir, path)


def save_pins(pins):
    write_json(os.path.join(state_dir(), "pins.json"), pins)


def cliphist_lines():
    try:
        return subprocess.run(["cliphist", "list"], capture_output=True, text=True).stdout.splitlines()
    except Exception:
        return []


def decode_bytes(iid):
    return subprocess.run(["cliphist", "decode", str(iid)], capture_output=True).stdout


def migrate_pins(cache_dir, path):
    """One-time import of the old pinned.json (a list of cliphist ids). Ids
    that cliphist already trimmed are gone for good."""
    pins = []
    old = os.path.join(cache_dir, "pinned.json")
    try:
        with open(old) as f:
            old_ids = [str(i) for i in json.load(f)]
    except Exception:
        old_ids = []
    if old_ids:
        existing = {l.split("\t", 1)[0] for l in cliphist_lines() if "\t" in l}
        for iid in old_ids:
            if iid in existing:
                add_pin(pins, iid)
    save_pins(pins)
    return pins


def is_binary_line(line):
    return "[[ binary data" in line


def add_pin(pins, iid):
    data = decode_bytes(iid)
    if not data:
        return
    entry = {"src_id": str(iid), "ts": int(time.time())}
    line = next((l for l in cliphist_lines() if l.startswith(f"{iid}\t")), "")
    if is_binary_line(line):
        key = hashlib.sha1(data).hexdigest()
        fname = key + ".png"
        with open(os.path.join(state_dir(), "pins", fname), "wb") as f:
            f.write(data)
        entry.update(key=key, type="image", image=fname)
    else:
        text = data.decode("utf-8", errors="replace")
        entry.update(key=hashlib.sha1(data).hexdigest(), type="text", text=text)
    if any(p["key"] == entry["key"] for p in pins):
        return
    pins.append(entry)


def remove_pin(pins, pin):
    if pin.get("image"):
        try:
            os.remove(os.path.join(state_dir(), "pins", pin["image"]))
        except Exception:
            pass
    pins.remove(pin)


def find_pin(pins, iid):
    iid = str(iid)
    if iid.startswith("pin-"):
        return next((p for p in pins if p["key"].startswith(iid[4:])), None)
    return next((p for p in pins if p.get("src_id") == iid), None)


def toggle_pin(iid, cache_dir):
    pins = load_pins(cache_dir)
    pin = find_pin(pins, iid)
    if pin:
        remove_pin(pins, pin)
    elif not str(iid).startswith("pin-"):
        add_pin(pins, iid)
    save_pins(pins)


def delete_item(iid, cache_dir):
    try:
        pins = load_pins(cache_dir)
        if str(iid).startswith("pin-"):
            pin = find_pin(pins, iid)
            if pin:
                remove_pin(pins, pin)
                save_pins(pins)
            return
        for line in cliphist_lines():
            if line.startswith(f"{iid}\t"):
                subprocess.run(["cliphist", "delete"], input=line.encode("utf-8"))
                break
        img_path = os.path.join(cache_dir, f"{iid}.png")
        if os.path.exists(img_path):
            os.remove(img_path)
    except Exception:
        pass


# ── Full text index ───────────────────────────────────────────────────
# cliphist only lists a 100 character preview. The full text of every entry
# is read once and kept in fulltext.json (ids never change), so searching
# can look inside long texts, and does so across the whole history.

def load_fulltext(cache_dir, lines):
    path = os.path.join(cache_dir, "fulltext.json")
    try:
        with open(path) as f:
            cache = json.load(f)
    except Exception:
        cache = {}
    ids = [l.split("\t", 1)[0] for l in lines if "\t" in l and not is_binary_line(l)]
    missing = [i for i in ids if i not in cache]

    def read(iid):
        data = decode_bytes(iid)
        text = data.decode("utf-8", errors="replace")
        return iid, {"t": text[:SEARCH_CAP], "h": hashlib.sha1(data).hexdigest()}

    if missing:
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
            for iid, rec in ex.map(read, missing):
                cache[iid] = rec
    keep = set(ids)
    pruned = {k: v for k, v in cache.items() if k in keep}
    if missing or len(pruned) != len(cache):
        try:
            write_json(path, pruned)
        except Exception:
            pass
    return pruned


def one_line(text, cap=PREVIEW_CAP):
    return " ".join(text.split())[:cap]


def build_records(lines, cache_dir, pins):
    """All entries, newest first: pins, then history without the entries a
    pin already holds."""
    fulltext = load_fulltext(cache_dir, lines)
    pin_keys = {p["key"] for p in pins}
    pin_src = {p.get("src_id") for p in pins}
    records = []

    for pin in reversed(pins):
        iid = "pin-" + pin["key"][:16]
        if pin["type"] == "image":
            records.append({"id": iid, "content": os.path.join(state_dir(), "pins", pin["image"]),
                            "type": "image", "pinned": True, "search": ""})
        else:
            text = pin["text"]
            img = check_image_path(text)
            records.append({"id": iid, "content": img or one_line(text), "type": "image" if img else "text",
                            "pinned": True, "search": text[:SEARCH_CAP]})

    for line in lines:
        if "\t" not in line:
            continue
        iid, preview = line.split("\t", 1)
        if iid in pin_src:
            continue
        if is_binary_line(line):
            records.append({"id": iid, "content": os.path.join(cache_dir, f"{iid}.png"),
                            "type": "image", "pinned": False, "search": "", "_decode": True})
            continue
        rec = fulltext.get(iid)
        if rec and rec["h"] in pin_keys:
            continue
        search = rec["t"] if rec else preview
        img = check_image_path(preview)
        if img:
            records.append({"id": iid, "content": img, "type": "image", "pinned": False, "search": ""})
        else:
            records.append({"id": iid, "content": preview.strip(), "type": "text",
                            "pinned": False, "search": search})
    return records


def get_cliphist():
    cache_dir = os.environ.get("QS_CACHE_CLIPBOARD", os.path.expanduser("~/.cache/quickshell/clipboard"))
    if len(sys.argv) > 3:
        cache_dir = sys.argv[-1]

    os.makedirs(cache_dir, exist_ok=True)

    if len(sys.argv) > 1:
        action = sys.argv[1]
        if action == "wipe":
            # Clears the history; pins are kept on purpose
            subprocess.run(["cliphist", "wipe"])
            try:
                for f in os.listdir(cache_dir):
                    os.remove(os.path.join(cache_dir, f))
            except Exception:
                pass
            print("[]")
            return
        elif action == "delete" and len(sys.argv) > 2:
            delete_item(sys.argv[2], cache_dir)
            return
        elif action == "pin" and len(sys.argv) > 2:
            toggle_pin(sys.argv[2], cache_dir)
            return
        elif action == "decode" and len(sys.argv) > 2:
            iid = sys.argv[2]
            pin = find_pin(load_pins(cache_dir), iid) if iid.startswith("pin-") else None
            if pin:
                if pin["type"] == "image":
                    with open(os.path.join(state_dir(), "pins", pin["image"]), "rb") as f:
                        sys.stdout.buffer.write(f.read())
                else:
                    sys.stdout.buffer.write(pin["text"].encode("utf-8"))
            else:
                sys.stdout.buffer.write(decode_bytes(iid))
            sys.stdout.buffer.flush()
            return
        elif action == "index":
            # Every text entry with its full text, for searching the whole history
            records = build_records(cliphist_lines(), cache_dir, load_pins(cache_dir))
            out = [{k: v for k, v in r.items() if not k.startswith("_")}
                   for r in records if r["type"] == "text"]
            print(json.dumps(out))
            return

    offset = int(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1].isdigit() else 0
    limit = int(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2].isdigit() else 12

    try:
        all_lines = cliphist_lines()
        records = build_records(all_lines, cache_dir, load_pins(cache_dir))
    except Exception:
        print("[]")
        return

    if offset == 0:
        threading.Thread(target=cleanup_cache, args=(all_lines, cache_dir), daemon=True).start()

    page = records[offset:offset + limit]
    decode_tasks = [(r["id"], r["content"]) for r in page if r.get("_decode")]
    if decode_tasks:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(decode_tasks))) as executor:
            for iid, img_path in decode_tasks:
                executor.submit(decode_image, iid, img_path)

    # The page does not need the search text; the index action carries it
    items = [{k: v for k, v in r.items() if not k.startswith("_") and k != "search"} for r in page]
    print(json.dumps(items))


if __name__ == "__main__":
    get_cliphist()
