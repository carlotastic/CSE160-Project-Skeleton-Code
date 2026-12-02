# Project 4 shared test setup.
# Topology p4star.topo: bidirectional links 1-2, 2-3, 2-4 only (node 2 forwards),
# no_noise.txt, so every client/server pair is two hops apart.
import os
import sys
from TestSim import TestSim


def banner(text):
    print "=" * 78
    print "=== " + text
    print "=" * 78
    sys.stdout.flush()


def setup(seed=1, converge=60):
    # P4_SEED=<n> overrides the random seed (radio timing / collisions change with it)
    seed = int(os.environ.get("P4_SEED", seed))
    s = TestSim()
    s.t.randomSeed(seed)
    print "random seed %d" % seed
    s.runTime(1)
    s.loadTopo("p4star.topo")
    # P4_NOISE=<file in noise/> overrides the noise trace (default: stable links)
    noise = os.environ.get("P4_NOISE", "no_noise.txt")
    s.loadNoise(noise)
    s.bootAll()
    print "noise trace %s" % noise

    banner("routing: neighbor discovery + DV converge for %d s, then verify routes with ping" % converge)
    s.runSeconds(converge)
    s.addChannel(s.ROUTING_CHANNEL)
    for (a, b) in [(1, 3), (1, 4), (4, 3)]:
        s.ping(a, b, "check")
        s.runSeconds(3)
    s.routeDMP(1)
    s.runSeconds(1)
    s.removeChannel(s.ROUTING_CHANNEL)

    # Project 4 evidence channels (+ transport state changes / timeouts)
    s.addChannel(s.SOCKET_CHANNEL)
    s.addChannel(s.APP_CHANNEL)
    s.addChannel(s.TRANSPORT_CHANNEL)
    return s


# show IP forwarding for a short window so the multi-hop path of the data is visible
def showRoutes(s, secs):
    print "--- routing channel ON for %.1f s (data segments forwarded via node 2) ---" % secs
    s.addChannel(s.ROUTING_CHANNEL)
    s.runSeconds(secs)
    s.removeChannel(s.ROUTING_CHANNEL)
    print "--- routing channel OFF ---"


def gap(s):
    # TestSim reuses one command packet: give each command its own moment
    s.runSeconds(0.5)
