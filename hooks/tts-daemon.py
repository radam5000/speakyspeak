#!/usr/bin/env python3
# SpeakySpeak warm TTS daemon.
#
# The Stop hook used to spawn the Kokoro CLI cold on every reply, paying a ~3s
# model-load tax each time. This daemon loads Kokoro ONCE at login, warms the
# MLX graph, and then renders each reply in well under a second. It's launched
# by launchd (com.adamraabe.speakyspeak-tts) with KeepAlive so a crash restarts
# it; if it's down or unresponsive the hook falls back to the cold CLI, so this
# is a pure speedup with no new failure mode.
#
# Protocol (a filesystem queue, mirroring the deck's own design):
#   hook  → writes  <RENDER>/<id>.req   (json: {text, voice, speed, out})
#   daemon → writes <out> (wav, atomic) then <RENDER>/<id>.done  ("ok" | "err:*")
#   daemon touches  <RENDER>/daemon.alive every ~2s — the hook only uses the
#                   daemon when that heartbeat is fresh, else it goes cold.
#   daemon also writes <out>.words.json before the .done: when each spoken
#                   word starts and ends, [{"w","s","e"}] in seconds, for the
#                   iPhone's read-along (Adam, 11/30). Best effort: no file
#                   means no timings, never a failed render.

import contextlib
import glob
import json
import logging
import os
import re
import sys
import threading
import time
import traceback

RENDER = "/tmp/claude-speech/render"
ALIVE = os.path.join(RENDER, "daemon.alive")
LOG = "/tmp/claude-speech/tts-daemon.log"
MODEL_ID = "mlx-community/Kokoro-82M-bf16"
# The project default voice. It appears in FIVE places that must stay in sync
# (grep the id when changing): speak-reply.sh KOKORO_VOICE fallback, this file,
# main.swift SettingsStore (x2), install.sh's pre-cache, and the docs.
# 2026-08-17: was af_heart here while the hook asked for bf_lily — the offline
# daemon could never fetch it and every fresh install's first reply fell to the
# cold CLI (Sasha's install report, Defect 1).
DEFAULT_VOICE = "bf_lily"
STALE_SECS = 90          # a request older than this: the hook already gave up
# The hook itself waits in 0.05s ticks, so polling faster than that bought
# nothing: 0.02 was 50 wakeups a second, ~41 CPU-minutes over 43 hours.
IDLE_SLEEP = 0.05        # poll cadence when no work is pending
LOG_MAX = 2 * 1024 * 1024  # past this at startup, the old log moves to .old
ALIVE_EVERY = 2.0        # heartbeat interval


# Words Kokoro says wrong (Adam, 2026-12-01). Each one is handed to Kokoro
# in its own pronunciation markup, [word](/phonemes/), just before the render,
# so the deck, the preview and the iPhone's read-along still show the word as
# written. Whole words, any case. Phonemes are misaki's (Kokoro's phonemizer):
# see what Kokoro does with a spelling now by running, in the mlx-audio python,
#   KokoroPipeline(lang_code="a", model=None, repo_id=MODEL_ID).g2p("word")[0]
# Only the daemon applies these; the rare cold-CLI fallback and `say` read the
# plain word. Add a line here, then restart the daemon:
#   launchctl kickstart -k gui/$(id -u)/com.adamraabe.speakyspeak-tts
SAY_AS = {
    "Gattaca": "ɡˈætəkə",            # the film: GAT-uh-kuh (Adam), not gat-AH-kuh
    "NYC": "ˌɛnwˌIsˈi",              # lowercase "nyc" (a .nyc address) read as "nick"
    "nycspots": "ˌɛnwˌIsˈi spˈɑts",  # the project's name
}
# A word glued to a dot (siteunseen.nyc) gets " dot " in its place: the
# markup only works with a space before it (glued, misaki said "nick" anyway
# and dropped the next word).
SAY_AS_RE = re.compile(r"((?<=\w)\.)?(?<![\w\[])(%s)(?![\w\]]|\.\w)" % "|".join(
    re.escape(w) for w in sorted(SAY_AS, key=len, reverse=True)), re.IGNORECASE)
SAY_AS_LOWER = {w.lower(): ps for w, ps in SAY_AS.items()}


def say_as(text):
    return SAY_AS_RE.sub(lambda m: "%s[%s](/%s/)" % (
        " dot " if m.group(1) else "", m.group(2), SAY_AS_LOWER[m.group(2).lower()]), text)


# A person's own words: ~/.claude/speak-words.json, {"Kyiv": "kˈiɪv"}, exact case, the same
# phonemes as above. No file, no difference. On Adam's Pro, Readfreq keeps it up to date with the
# names Claude found said wrong in his articles (Adam, 12/30: "yes, speakyspeak can also use
# the fixes"; readfreq/bin/proof.py). Read again when it changes, so nothing needs a restart.
OWN_WORDS = os.path.expanduser("~/.claude/speak-words.json")
OWN = {"at": None, "words": {}, "re": None}


def own_words(text):
    try:
        at = os.stat(OWN_WORDS).st_mtime
    except OSError:
        return text
    if at != OWN["at"]:
        OWN["at"] = at
        try:
            with open(OWN_WORDS) as f:
                words = {w: ps for w, ps in json.load(f).items()
                         if isinstance(ps, str) and ps and not re.search(r"[/()\[\]]", ps) and re.fullmatch(r"\w(?:[\w'’.&-]*\w)?", w)}
        except (OSError, ValueError, AttributeError) as e:
            log("speak-words.json can't be read (non-fatal): %r" % e)
            words = {}
        OWN["words"] = words
        OWN["re"] = re.compile(r"\[[^\]]*\]\(/[^/]*/\)|(?<![\w./@\[-])(%s)(['’]s)?(?![\w\]/@-]|\.\w)" % "|".join(
            re.escape(w) for w in sorted(words, key=len, reverse=True))) if words else None
    if not OWN["re"]:
        return text

    def put(m):
        if not m.group(1):
            return m.group(0)                    # marked already
        ps = OWN["words"][m.group(1)]
        if m.group(2):
            ps += "ᵻz" if ps[-1] in "szʃʒʧʤ" else "s" if ps[-1] in "ptkfθ" else "z"
        return "[%s%s](/%s/)" % (m.group(1), m.group(2) or "", ps)
    return OWN["re"].sub(put, text)


def log(msg):
    try:
        with open(LOG, "a") as f:
            f.write("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), msg))
    except Exception:
        pass


def setup_logging():
    """Give the libraries' own warnings a file that stays open.

    Until 2026-09-24 the first library warning fired while stderr was
    redirected into a per-render `with open(LOG)` block, so Python's logging
    built its default handler on THAT file, which closed right after. Every
    later warning then failed with "--- Logging error --- ValueError: I/O
    operation on closed file" plus a full traceback (534 of them in two days),
    burying the real messages. A root handler set up here, before mlx_audio
    is imported, means that default handler is never created.
    """
    try:
        if os.path.getsize(LOG) > LOG_MAX:
            os.replace(LOG, LOG + ".old")
    except OSError:
        pass
    h = logging.FileHandler(LOG)
    h.setFormatter(logging.Formatter("%(asctime)s %(name)s: %(message)s", "%Y-%m-%d %H:%M:%S"))
    root = logging.getLogger()
    root.handlers[:] = [h]
    root.setLevel(logging.WARNING)
    # Routine for this voice on every render, so they only hid real problems:
    # bf_lily (British) is loaded into the American pipeline by design, and
    # the phonemizer's word-count note is harmless.
    class Routine(logging.Filter):
        def filter(self, rec):
            m = str(rec.msg)
            return not (m.startswith("Language mismatch") or m.startswith("words count mismatch"))
    h.addFilter(Routine())


@contextlib.contextmanager
def quiet():
    """Drop the library's console chatter during a render. It printed each
    reply's full text ("Text: ...") into a world-readable /tmp log."""
    with open(os.devnull, "w") as null, contextlib.redirect_stdout(null), contextlib.redirect_stderr(null):
        yield


def touch_alive():
    try:
        with open(ALIVE, "w") as f:
            f.write(str(int(time.time())))
    except Exception:
        pass


def write_status(path, status):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(status)
    os.replace(tmp, path)


# Word timings. Kokoro already works out when every word starts and ends
# (KokoroPipeline.join_timestamps sets start_ts and end_ts on each token) and
# generate_audio throws them away. Wrapping the pipeline's __call__ keeps
# each segment's tokens and audio length as the render passes through, so
# the audio itself is made exactly as before. A special method is looked up
# on the class, so the wrap goes there; the daemon renders one reply at a
# time, so one list is enough.
CAPTURED = None


def capture_word_timings():
    try:
        from mlx_audio.tts.models.kokoro.pipeline import KokoroPipeline
    except Exception as e:
        log("word timings off (no KokoroPipeline): %r" % e)
        return
    orig = KokoroPipeline.__call__

    def call(self, *a, **k):
        for r in orig(self, *a, **k):
            if CAPTURED is not None:
                try:
                    n = r.audio.shape[-1] if r.audio is not None else 0
                    CAPTURED.append((list(r.tokens or []), n))
                except Exception:
                    pass
            yield r
    KokoroPipeline.__call__ = call


def words_from(captured, sample_rate):
    out, offset = [], 0.0
    for tokens, n in captured:
        for t in tokens:
            s, e = getattr(t, "start_ts", None), getattr(t, "end_ts", None)
            w = (getattr(t, "text", "") or "").strip()
            if s is None or e is None or not w:
                continue
            out.append({"w": w, "s": round(offset + s, 3), "e": round(offset + e, 3)})
        offset += n / float(sample_rate)
    return out


def main():
    global CAPTURED
    os.makedirs(RENDER, exist_ok=True)
    setup_logging()
    # A fresh daemon owns a clean queue — any leftover reqs/dones predate us and
    # no live hook is waiting on them.
    for p in glob.glob(os.path.join(RENDER, "*.req")) + glob.glob(os.path.join(RENDER, "*.done")):
        try:
            os.remove(p)
        except Exception:
            pass

    log("loading %s ..." % MODEL_ID)
    t0 = time.time()
    from mlx_audio.tts.generate import generate_audio
    from mlx_audio.tts.utils import load_model
    model = load_model(model_path=MODEL_ID)
    capture_word_timings()

    # Warm the MLX graph with a throwaway render so the FIRST real reply is fast
    # too (the initial compile is ~1.5s; pay it here, not on Adam's first reply).
    try:
        warm = os.path.join(RENDER, ".warmup")
        # warm on the voice the hook will actually request, not just the default
        try:
            with open(os.path.expanduser("~/.claude/speak-voice-kokoro")) as vf:
                warm_voice = vf.read().strip() or DEFAULT_VOICE
        except OSError:
            warm_voice = DEFAULT_VOICE
        with quiet():
            generate_audio(text="Ready.", model=model, voice=warm_voice,
                           join_audio=True, file_prefix=warm,
                           audio_format="wav", verbose=False)
        for f in glob.glob(warm + "*"):
            try:
                os.remove(f)
            except Exception:
                pass
    except Exception as e:
        log("warmup failed (non-fatal): %r" % e)

    log("ready in %.1fs — watching %s" % (time.time() - t0, RENDER))
    touch_alive()
    # heartbeat on its own thread so a long render can't starve it (the hook
    # only trusts the daemon while this file is fresh)
    def heartbeat():
        while True:
            touch_alive()
            time.sleep(ALIVE_EVERY)
    threading.Thread(target=heartbeat, daemon=True).start()

    while True:
        now = time.time()
        try:
            pending = sorted(n for n in os.listdir(RENDER)
                             if n.endswith(".req") and not n.startswith("."))
        except FileNotFoundError:
            os.makedirs(RENDER, exist_ok=True)
            pending = []

        if not pending:
            time.sleep(IDLE_SLEEP)
            continue

        for name in pending:
            path = os.path.join(RENDER, name)
            rid = name[:-4]
            done = os.path.join(RENDER, rid + ".done")
            try:
                if now - os.path.getmtime(path) > STALE_SECS:
                    os.remove(path)
                    continue
                with open(path) as f:
                    req = json.load(f)
                os.remove(path)

                text = (req.get("text") or "").strip()
                voice = req.get("voice") or DEFAULT_VOICE
                out = req["out"]
                speed = float(req.get("speed", 1.0))
                if not text:
                    write_status(done, "err:empty")
                    continue

                scratch = os.path.join(RENDER, ".render-" + rid)
                rt = time.time()
                CAPTURED = []
                try:
                    with quiet():
                        generate_audio(text=own_words(say_as(text)), model=model, voice=voice, speed=speed,
                                       join_audio=True, file_prefix=scratch,
                                       audio_format="wav", verbose=False)
                    captured = CAPTURED
                finally:
                    CAPTURED = None
                src = scratch + ".wav"
                if os.path.exists(src) and os.path.getsize(src) > 0:
                    try:
                        words = words_from(captured, getattr(model, "sample_rate", 24000))
                        if words:
                            with open(out + ".words.json.tmp", "w") as wf:
                                json.dump(words, wf, separators=(",", ":"))
                            os.replace(out + ".words.json.tmp", out + ".words.json")
                    except Exception as e:
                        log("word timings failed for %s (non-fatal): %r" % (rid, e))
                    os.replace(src, out)
                    write_status(done, "ok")
                    log("rendered %s in %.2fs (voice=%s, %d chars)"
                        % (rid, time.time() - rt, voice, len(text)))
                else:
                    write_status(done, "err:no-output")
                    log("no output for %s" % rid)
            except Exception:
                log("error on %s: %s" % (name, traceback.format_exc().replace("\n", " | ")))
                try:
                    write_status(done, "err:exception")
                except Exception:
                    pass
                try:
                    os.remove(path)
                except Exception:
                    pass


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
    except Exception:
        log("fatal: " + traceback.format_exc().replace("\n", " | "))
        try:
            os.remove(ALIVE)   # so the hook falls back immediately
        except Exception:
            pass
        sys.exit(1)
