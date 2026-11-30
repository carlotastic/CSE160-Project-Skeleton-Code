# Project 3 Extra Credit: Congestion Control

## What we added
We added congestion control to our TCP, behind a switch in `includes/tcp.h`:
`#define USE_CONGESTION_CONTROL 0` is the required version (fixed 44-byte window),
and `1` turns on congestion control. We left it at 0 for the main submission.

Each connection now keeps a **congestion window (cwnd)** and a **slow-start threshold (ssthresh)**:

- **Start:** when a connection becomes ESTABLISHED, cwnd = 11 bytes (1 segment) and ssthresh = 128.
- **Slow start (cwnd < ssthresh):** every ACK for new data adds 1 segment (11 bytes),
  so cwnd roughly doubles every round trip.
- **Congestion avoidance (cwnd >= ssthresh):** cwnd only goes up by 1 segment after a whole
  window's worth of bytes gets ACKed. This is the "additive increase" part.
- **Send limit:** the sender can only have `min(cwnd, receiver window)` bytes unACKed.
  cwnd is capped at 128 bytes, which is our send buffer size, so the sender also never
  goes past its local storage. With the switch off, the limit is `min(44, receiver window)` like before.

## Congestion signal and response
We treat a lost segment as the sign that the network is overloaded. There are two ways we notice it:

| Signal | What it means | What we do |
|---|---|---|
| **3 duplicate ACKs** (same ACK number 3 times, nothing new ACKed, window unchanged) | One segment got lost but later ones still got through, so the network is still working | **Halve:** ssthresh = in-flight / 2 (at least 2 segments), cwnd = ssthresh, and resend right away ("fast retransmit") instead of waiting 3 seconds |
| **Timeout** (nothing ACKed for ~3 s) | Nothing is getting through, which is much worse | **Back to 1 segment:** ssthresh = in-flight / 2, cwnd = 11 bytes, slow start again |

Halving is the "multiplicative decrease" part. We also keep a `recover` point so one loss
doesn't cut the window over and over: we ignore more duplicate ACKs until everything
that was in flight at the time of the loss is ACKed.

## Experiment
**Topology (`topo/dumbbell.topo`):**

```
  1 ─┐
     3 ── 4 ── 5 (server)
  2 ─┘
```

Nodes 1 and 2 are both clients and node 5 is the server, so both flows share the path 3 → 4 → 5.
Nodes 1 and 2 can't hear each other (hidden terminals), so their packets collide at node 3.
That is where the congestion comes from.

**Traffic (`ccTest.py`):** no noise model, 60 s for routing to settle, then a server on 5:20 and
two flows started 1 s apart (1:10 → 5:20 and 2:12 → 5:20), 2000 bytes each.
We ran 3 random seeds with the fixed window (mode 0) and the same 3 seeds with congestion control (mode 1),
using the same topology and traffic each time.

**How we measured (`ccReport.py` reads the logs):**
- **Throughput** = 2000 bytes / (time from CONNECTED until the FIN is sent). The FIN only goes out after all data is ACKed.
- **Resent bytes** = total bytes in DATA_TX lines − 2000
- **Fairness** = Jain's index, (x1 + x2)² / (2(x1² + x2²)). 1.0 means both flows got the same speed.

## Results
In every run, the server got both full 2000-byte streams with **0 mismatches**.

| Run | Node 1 (B/s) | Node 2 (B/s) | Total (B/s) | Resent (B) | Timeouts | Fast rtx | Fairness |
|---|---|---|---|---|---|---|---|
| Fixed, seed 1 | 15.8 | 14.3 | 30.0 | 680 | 16 | 0 | 0.998 |
| Fixed, seed 2 | 17.3 | 15.8 | 33.0 | 273 | 7 | 0 | 0.998 |
| Fixed, seed 3 | 15.2 | 15.9 | 31.1 | 484 | 11 | 0 | 1.000 |
| CC, seed 1 | 16.9 | 12.2 | 29.1 | 1282 | 16 | 8 | 0.975 |
| CC, seed 2 | 13.6 | 12.3 | 25.8 | 1429 | 19 | 9 | 0.997 |
| CC, seed 3 | 14.5 | 13.2 | 27.7 | 1286 | 9 | 11 | 0.998 |

| Average | Total throughput | Resent | Fairness |
|---|---|---|---|
| Fixed window (44 B) | 31.4 B/s | 479 B | 0.998 |
| Congestion control | 27.5 B/s | 1332 B | 0.990 |

## Congestion window over time

![cwnd plot](cwnd_plot.png)

This is seed 1 with congestion control. You can see every part working:
- the steep climb at the start is **slow start** (node 1 reaches 128 bytes in about 7 seconds)
- the staircase going up 11 bytes at a time is **additive increase**
- ▼ is **3 duplicate ACKs** (cwnd cut in half)
- ✕ is a **timeout** (cwnd back to 11 bytes). The row of ✕ around 108–122 s is node 2
  timing out several times in a row before getting through again.
- the two flows take turns being higher, and neither one gets stuck at the bottom, which is why fairness stayed at 0.99 or higher

## What we found
On this topology, congestion control was actually **a little worse** than the fixed window:
about 12% less throughput and almost 3× the resent bytes. Fairness was about the same. We think there are three reasons:

1. **The window got too big.** With ssthresh at 128, slow start grew cwnd way past 44 bytes.
   With both senders sending 2–3× more at once, there were more collisions at node 3.
2. **Our loss isn't the usual kind of congestion.** In a real network, loss usually means a
   router's queue filled up. Here it is mostly nodes 1 and 2 talking over each other.
   The fixed 44-byte window happened to already be a good size for this network.
3. **Go-Back-N makes every loss expensive.** After fast retransmit or a timeout, we resend
   everything from the oldest unACKed byte. A bigger window means more bytes get resent each time.

Even so, congestion control still did what it's supposed to: each sender backed off on its own
when it saw loss and slowly probed for more room after that, and both flows finished with all their data correct.
If we kept working on it, we would try starting ssthresh at 44 so slow start stops at a size we know works,
and only resend the one lost segment on fast retransmit instead of the whole window.

## How to run
1. Set `USE_CONGESTION_CONTROL` in `includes/tcp.h` to 0 or 1, then run `make micaz sim`.
2. For each seed: `python ccTest.py <seed> > test_output/cc_mode<0 or 1>_seed<seed>.txt`
3. Run `python ccReport.py` to print the table.
4. Set the switch back to 0 and rebuild.