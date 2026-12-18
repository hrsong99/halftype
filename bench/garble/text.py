#!/usr/bin/env python3 -I
"""Public sentences for the garble bench: Taskmaster-1 USER turns (Google, CC BY 4.0), each with the two turns before it as context.

  text.py <self-dialogs.json> <out dir>    writes dev.tsv and test.tsv (id, context, sentence); no text belongs in the repo

The file is bench/compare/text.py's "en" source, at its pinned commit and SHA-256. Names are kept on purpose: no dictionary filter.
"""
import hashlib, json, random, sys

SHA = "1e590ed0ccee279e40c2fb9e083d3b9417477c6bfe35ce5b2277167698dd858d"
CHARS = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ ,.?!'")

raw = open(sys.argv[1], "rb").read()
if hashlib.sha256(raw).hexdigest() != SHA:
    sys.exit("not the pinned Taskmaster file")
rows = []
for d in json.loads(raw):
    said = [" ".join(u["text"].split()) for u in d["utterances"]]
    for i, u in enumerate(d["utterances"]):
        if u["speaker"] == "USER" and i >= 2 and 30 <= len(said[i]) <= 80 and set(said[i]) <= CHARS:
            rows.append((f"tm1-{d['conversation_id']}-{u['index']}", "\\n".join(said[i - 2:i]), said[i]))
picked = random.Random(20261218).sample(sorted(rows), 210)
for name, part in (("dev", picked[:60]), ("test", picked[60:])):
    with open(f"{sys.argv[2]}/{name}.tsv", "w") as f:
        f.writelines("\t".join(r) + "\n" for r in part)
    print(name, len(part), "sentences,", sum(len(r[2].split()) for r in part), "words")
