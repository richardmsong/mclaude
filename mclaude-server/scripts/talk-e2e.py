#!/usr/bin/env python3
"""Manual end-to-end check of watch Talk (docs/plan-watch-app.md -> Server -> Talk).

Plays a WAV file to a session as the watch would: G.711 mu-law, 16 kHz mono, 0.5 s chunks in real
time to POST /sessions/ID/talk/UUID/audio?seq=n, then POST /sessions/ID/talk/UUID/send.

    say --data-format=LEI16@16000 -o /tmp/talk.wav "Check the server logs. Then restart it."
    scripts/talk-e2e.py --base http://127.0.0.1:8399 --session s12 /tmp/talk.wav

Any PCM WAV works (8/16/24/32-bit, any rate, any channels); it's mixed to mono and resampled to
16 kHz by linear interpolation. Python 3 stdlib only.
"""
import argparse
import json
import struct
import sys
import time
import urllib.error
import urllib.request
import uuid
import wave

RATE = 16000
CHUNK = RATE // 2  # 0.5 s


def read_wav(path):
    """Returns 16 kHz mono samples as ints in [-32768, 32767]."""
    with wave.open(path, "rb") as w:
        channels, width, rate, frames = w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()
        raw = w.readframes(frames)
    count = len(raw) // width
    if width == 1:
        values = [b - 128 << 8 for b in raw]
    elif width == 2:
        values = list(struct.unpack("<%dh" % count, raw))
    elif width == 3:
        values = [int.from_bytes(raw[i:i + 3], "little", signed=True) >> 8 for i in range(0, len(raw), 3)]
    elif width == 4:
        values = [v >> 16 for v in struct.unpack("<%di" % count, raw)]
    else:
        sys.exit("unsupported sample width %d" % width)
    mono = [sum(values[i:i + channels]) // channels for i in range(0, len(values), channels)]
    if rate == RATE:
        return mono
    out_len = int(len(mono) * RATE / rate)
    out = []
    for i in range(out_len):
        pos = i * rate / RATE
        j = int(pos)
        frac = pos - j
        a = mono[j]
        b = mono[j + 1] if j + 1 < len(mono) else a
        out.append(int(a + (b - a) * frac))
    return out


def mulaw(sample):
    """G.711 mu-law encode of one 16-bit sample."""
    sign = 0x80 if sample < 0 else 0
    s = min(abs(sample), 32635) + 0x84
    exponent, mask = 7, 0x4000
    while exponent > 0 and not (s & mask):
        exponent -= 1
        mask >>= 1
    mantissa = (s >> (exponent + 3)) & 0x0F
    return ~(sign | (exponent << 4) | mantissa) & 0xFF


def request(method, url, token, body=None, content_type=None, timeout=30):
    headers = {}
    if token:
        headers["Authorization"] = "Bearer " + token
    if content_type:
        headers["Content-Type"] = content_type
    req = urllib.request.Request(url, data=body, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except (urllib.error.URLError, OSError) as e:
        return 0, str(e).encode()


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--base", required=True, help="server base URL, e.g. http://127.0.0.1:8399")
    p.add_argument("--token", default=None, help="bearer token (omit for local owner access)")
    p.add_argument("--session", required=True, help="session id, e.g. s12")
    p.add_argument("--talk", default=None, help="talk id (default: a new UUID)")
    p.add_argument("--fast", action="store_true", help="don't pace chunks in real time")
    p.add_argument("--cancel", action="store_true", help="DELETE the talk instead of sending it")
    p.add_argument("wav")
    args = p.parse_args()

    samples = read_wav(args.wav)
    audio = bytes(mulaw(s) for s in samples)
    chunks = [audio[i:i + CHUNK] for i in range(0, len(audio), CHUNK)]
    talk = args.talk or str(uuid.uuid4()).upper()
    base = "%s/sessions/%s/talk/%s" % (args.base.rstrip("/"), args.session, talk)
    print("talk %s: %.1f s of audio, %d chunks" % (talk, len(samples) / RATE, len(chunks)))

    start = time.monotonic()

    def t():
        return "%7.2fs" % (time.monotonic() - start)

    for seq, data in enumerate(chunks):
        if not args.fast:
            due = start + seq * 0.5
            if due > time.monotonic():
                time.sleep(due - time.monotonic())
        sent = time.monotonic()
        status, body = request("POST", "%s/audio?seq=%d" % (base, seq), args.token, data, "application/octet-stream")
        rtt = (time.monotonic() - sent) * 1000
        if status != 200:
            print(t(), "chunk %d -> HTTP %d %s" % (seq, status, body.decode(errors="replace")))
            if status in (409, 413, 501):
                return 1
            continue
        reply = json.loads(body)
        print(t(), "chunk %3d %5.0f ms  through=%3d  %s" % (seq, rtt, reply.get("through"), reply.get("text")))

    if args.cancel:
        status, body = request("DELETE", base, args.token)
        print(t(), "cancel -> HTTP %d %s" % (status, body.decode(errors="replace")))
        return 0

    sent = time.monotonic()
    status, body = request("POST", base + "/send", args.token, json.dumps({"chunks": len(chunks)}).encode(),
                           "application/json")
    print(t(), "send -> HTTP %d in %.0f ms" % (status, (time.monotonic() - sent) * 1000))
    print(body.decode(errors="replace"))
    return 0 if status == 200 else 1


if __name__ == "__main__":
    sys.exit(main())
