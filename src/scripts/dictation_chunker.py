#!/usr/bin/env python3
"""Records the microphone and cuts it into WAV chunks at natural pauses.

usage: dictation_chunker.py <output-dir>

Chunks are cut at the first pause (>= 0.5 s) after 20 s of speech, or at 55 s
whatever happens, so every chunk stays far below the transcription API limit
and long dictations have no overall limit. Chunks that are only silence are
dropped (Whisper invents text for silence).

Protocol on stdout, one line each:
  MUTED            the default microphone is muted; nothing is recorded
  SILENT           the first seconds were digital silence (mic off/unplugged)
  LEVEL <0-1>      current input level, about 10 times a second
  CHUNK <path>     a finished chunk, ready to transcribe
  END              recording finished and the last chunk was flushed

Signals: SIGINT/SIGTERM stop and flush, SIGUSR1 toggles pause.
"""
import array
import collections
import math
import os
import select
import signal
import subprocess
import sys
import time
import wave

RATE = 16000
FRAME = RATE // 10            # 100 ms
MIN_CHUNK = 20 * 10           # frames before a pause may cut
MAX_CHUNK = 55 * 10           # hard cut
PAUSE_FRAMES = 5              # 0.5 s of quiet
# Pause detection adapts to the room: the noise floor is the quietest frame of
# the last 3 s, so a noisy microphone still gets pauses detected. A chunk is
# only dropped when it is practically digital silence; anything else goes to
# the transcription, because losing real speech is worse than a stray word.
SPEECH_MIN_RMS = 120
TAIL_GRACE = 0.4              # keep recording this long after stop
DRAIN_MAX = 1.5               # then wait at most this long for the pipe to drain
SILENT_CHECK = 30             # frames (3 s) of digital silence => SILENT

out_dir = sys.argv[1]
os.makedirs(out_dir, exist_ok=True)
for old in os.listdir(out_dir):      # leftovers from a cancelled or failed run
    if old.startswith("chunk") and old.endswith(".wav"):
        os.remove(os.path.join(out_dir, old))

stop = False
paused = False


def on_stop(*_):
    global stop
    stop = True


def on_pause(*_):
    global paused
    paused = not paused


signal.signal(signal.SIGINT, on_stop)
signal.signal(signal.SIGTERM, on_stop)
signal.signal(signal.SIGUSR1, on_pause)


def say(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


def rms(frame):
    if not frame:
        return 0
    return math.sqrt(sum(s * s for s in frame) / len(frame))


# Muted default source: recording would only produce silence
try:
    vol = subprocess.run(["wpctl", "get-volume", "@DEFAULT_AUDIO_SOURCE@"],
                         capture_output=True, text=True, timeout=3).stdout
    if "MUTED" in vol:
        say("MUTED")
        say("END")
        sys.exit(0)
except Exception:
    pass

rec = subprocess.Popen(
    ["pw-record", "--raw", "--rate", str(RATE), "--channels", "1",
     "--format", "s16", "-"],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)

recent = collections.deque(maxlen=30)
index = 0
frames = []          # raw bytes per 100 ms frame in the current chunk
voiced = False
quiet_run = 0
total_frames = 0
heard_any = False
warned_silent = False


def flush():
    global index, frames, voiced, quiet_run
    if frames and voiced:
        index += 1
        path = os.path.join(out_dir, "chunk%04d.wav" % index)
        with wave.open(path, "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(RATE)
            w.writeframes(b"".join(frames))
        say("CHUNK " + path)
    frames = []
    voiced = False
    quiet_run = 0


buf = b""
need = FRAME * 2
fd = rec.stdout.fileno()
stop_at = None
signalled = False


def handle(raw):
    global voiced, quiet_run, total_frames, heard_any, warned_silent
    samples = array.array("h")
    samples.frombytes(raw)
    level = rms(samples)
    total_frames += 1
    say("LEVEL %.3f" % min(1.0, level / 6000.0))

    if max((abs(x) for x in samples), default=0) > 2:
        heard_any = True
    if not heard_any and not warned_silent and total_frames >= SILENT_CHECK:
        warned_silent = True
        say("SILENT")

    recent.append(level)
    floor = min(recent)
    quiet_below = floor * 1.8 + 150

    if paused:
        return

    frames.append(raw)
    if level >= SPEECH_MIN_RMS:
        voiced = True
    quiet_run = quiet_run + 1 if level < quiet_below else 0

    n = len(frames)
    if n >= MAX_CHUNK or (n >= MIN_CHUNK and quiet_run >= PAUSE_FRAMES):
        flush()


while True:
    now = time.monotonic()
    if stop and stop_at is None:
        stop_at = now
    # After stop: record a short tail (the last word is often still in the
    # mic buffer), then ask pw-record to finish and read until it closes.
    if stop_at is not None and not signalled and now - stop_at >= TAIL_GRACE:
        signalled = True
        rec.send_signal(signal.SIGINT)
    if signalled and now - stop_at >= TAIL_GRACE + DRAIN_MAX:
        break
    ready, _, _ = select.select([fd], [], [], 0.1)
    if not ready:
        continue
    try:
        data = os.read(fd, need)
    except InterruptedError:
        continue
    if not data:
        break
    buf += data
    while len(buf) >= need:
        raw, buf = buf[:need], buf[need:]
        handle(raw)

if len(buf) >= 2 and not paused:   # partial last frame
    handle(buf[:len(buf) // 2 * 2])

try:
    rec.terminate()
    rec.wait(timeout=2)
except subprocess.TimeoutExpired:
    rec.kill()
flush()
say("END")
