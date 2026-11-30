from __future__ import print_function
import re, glob

TOTAL = 2000           # bytes per flow
CLIENTS = [1, 2]

def secs(t):
    h, m, s = t.split(":")
    return int(h) * 3600 + int(m) * 60 + float(s)

def analyze(path):
    info = {}
    for n in CLIENTS:
        info[n] = {"start": None, "done": None, "sent": 0, "timeouts": 0, "fast": 0}
    results = []
    for line in open(path):
        m = re.match(r"(\d+:\d+:[\d.]+) DEBUG \((\d+)\): (.*)", line)
        if not m:
            continue
        t, node, msg = secs(m.group(1)), int(m.group(2)), m.group(3)
        if "closed OK, consumed" in msg:
            c = re.search(r"consumed (\d+) bytes, (\d+) mismatches", msg)
            results.append((int(c.group(1)), int(c.group(2))))
        if node not in info:
            continue
        d = info[node]
        if "CONNECTED, sending" in msg and d["start"] is None:
            d["start"] = t
        elif "ESTABLISHED -> FIN_WAIT_1" in msg:
            d["done"] = t                  # FIN goes out only after ALL data is ACKed
        elif "DATA_TX" in msg:
            d["sent"] += int(re.search(r"len=(\d+)", msg).group(1))
        elif "TIMEOUT" in msg and "ESTABLISHED" in msg:
            d["timeouts"] += 1
        elif "fast retransmit" in msg:
            d["fast"] += 1
    return info, results

rows = {0: [], 1: []}
for path in sorted(glob.glob("test_output/cc_mode*_seed*.txt")):
    mode = int(re.search(r"mode(\d)", path).group(1))
    info, results = analyze(path)
    tput = []
    line = path.split("/")[-1] + ":"
    for n in CLIENTS:
        d = info[n]
        if d["start"] is None or d["done"] is None:
            line += "  node %d DID NOT FINISH" % n
            tput.append(0.0)
            continue
        x = TOTAL / (d["done"] - d["start"])
        tput.append(x)
        line += "  node %d: %.1f B/s, resent %d B, %d timeouts, %d fast rtx;" % (
            n, x, d["sent"] - TOTAL, d["timeouts"], d["fast"])
    jain = (sum(tput) ** 2) / (len(tput) * sum(x * x for x in tput)) if sum(tput) > 0 else 0
    line += "  total %.1f B/s, fairness %.3f, server %s" % (sum(tput), jain, results)
    print(line)
    rows[mode].append((sum(tput), jain, sum(info[n]["sent"] - TOTAL for n in CLIENTS)))

for mode, name in [(0, "fixed window (44 B)"), (1, "congestion control")]:
    r = rows[mode]
    if r:
        print("%-22s avg total %.1f B/s, avg fairness %.3f, avg resent %.0f B over %d runs" % (
            name, sum(x[0] for x in r) / len(r), sum(x[1] for x in r) / len(r),
            sum(x[2] for x in r) / float(len(r)), len(r)))