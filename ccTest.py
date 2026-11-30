import sys
from TestSim import TestSim

def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 1
    s = TestSim()
    s.t.randomSeed(seed)
    print "=== seed %d ===" % seed
    s.runTime(1)
    s.loadTopo("dumbbell.topo")
    s.loadNoise("no_noise.txt")     # all loss comes from congestion (collisions), not noise
    s.bootAll()
    s.addChannel(s.TRANSPORT_CHANNEL)
    s.addChannel(s.TCP_DETAIL_CHANNEL)   # DATA_TX lines, to count bytes sent
    s.addChannel(s.CWND_CHANNEL)         # cwnd changes, for the plot

    s.runSeconds(60)                     # routing converges
    s.cmdTestServer(5, 20)
    s.runSeconds(1)

    print "=== two competing flows: 1:10 -> 5:20 and 2:12 -> 5:20, 2000 bytes each ==="
    s.cmdTestClient(1, 5, 10, 20, 2000)
    s.runSeconds(1)                      # TestSim needs a gap between commands
    s.cmdTestClient(2, 5, 12, 20, 2000)
    s.runSeconds(600)

if __name__ == '__main__':
    main()