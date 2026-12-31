#!/usr/bin/env python3
# A person's own words in the daemon (own_words in hooks/tts-daemon.py): whole words, exact case, never inside a
# path, an address or a word that is marked already, and a damaged file changes nothing. Makes no sound.
import importlib.util, json, os, pathlib, sys, tempfile
spec = importlib.util.spec_from_file_location("d", pathlib.Path(__file__).resolve().parent.parent / "hooks/tts-daemon.py")
d = importlib.util.module_from_spec(spec); spec.loader.exec_module(d)
d.log = lambda m: None
f = pathlib.Path(tempfile.mkdtemp()) / "speak-words.json"; d.OWN_WORDS = str(f)
bad = 0
def eq(a, b):
    global bad
    if a != b: bad += 1; print("FAIL\n  got  %r\n  want %r" % (a, b))
eq(d.own_words("Kyiv"), "Kyiv")                                     # no file
def write(x, n=[0]):
    f.write_text(x); n[0] += 10; os.utime(f, (n[0], n[0]))
write(json.dumps({"Kyiv": "kˈiɪv", "Raabe": "ɹˈɑbi", "Jr.": "x", "bad": "a/b", "Yun-Fat": "jˈunfˈæt"}, ensure_ascii=False))
eq(d.own_words("Kyiv, Kyiv's and Kyivan, kyiv."), "[Kyiv](/kˈiɪv/), [Kyiv's](/kˈiɪvz/) and Kyivan, kyiv.")
eq(d.own_words("~/Kyiv/x Kyiv.txt a@Kyiv [Kyiv](/z/) Yun-Fat bad"), "~/Kyiv/x Kyiv.txt a@Kyiv [Kyiv](/z/) [Yun-Fat](/jˈunfˈæt/) bad")
eq(d.own_words(d.say_as("NYC and Raabe")), "[NYC](/ˌɛnwˌIsˈi/) and [Raabe](/ɹˈɑbi/)")
write("{not json"); eq(d.own_words("Kyiv"), "Kyiv")
write("[]"); eq(d.own_words("Kyiv"), "Kyiv")
write("{}"); eq(d.own_words("Kyiv"), "Kyiv")
print("own words: ok" if not bad else "own words: %d failed" % bad); sys.exit(bool(bad))
