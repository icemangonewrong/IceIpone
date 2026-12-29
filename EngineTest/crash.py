"""The crashed thread's top frames from an .ips crash report."""
import json, sys
t = open(sys.argv[1]).read(); d = json.loads(t[t.index("\n") + 1:]); im = d["usedImages"]
print("CRASH", d.get("exception"), d.get("termination"), d.get("asi"))
for i, th in enumerate(d["threads"]):
    if th.get("triggered") or i == 0:
        print("CRASH thread", i, th.get("name"), th.get("queue"))
        for f in th["frames"][:22]: print("CRASH   ", im[f["imageIndex"]].get("name"), f.get("symbol"), f.get("symbolLocation"))
