# Scenario B: one client node, two servers (remote-endpoint handling).
# node 1 port 10 -> node 3 port 41, node 1 port 11 -> node 4 port 41.
from p4common import *


def main():
    s = setup()

    banner("SCENARIO B: 1:10 (B1) -> 3:41 and 1:11 (B2) -> 4:41, two servers on the same port number")
    s.cmdStreamServer(3, 41, readChunk=7)
    gap(s)
    s.cmdStreamServer(4, 41, readChunk=32)
    gap(s)
    # different chunk sizes on each side: 13-byte writes / 19-byte reads, 31 / 7
    s.cmdStreamClient(1, 10, 3, 41, "B1", writeChunk=13, readChunk=19)
    gap(s)
    s.cmdStreamClient(1, 11, 4, 41, "B2", writeChunk=31, readChunk=7)
    s.runSeconds(8)

    banner("both connections established and accepted BEFORE either transfer starts")
    s.cmdSocketDump(1)
    gap(s)
    s.cmdSocketDump(3)
    gap(s)
    s.cmdSocketDump(4)
    gap(s)

    banner("start both transfers (overlapping progress)")
    s.cmdStreamStart(1, 10)
    gap(s)
    s.cmdStreamStart(1, 11)
    showRoutes(s, 1.5)
    s.runSeconds(150)

    banner("after close: descriptors released, both listeners still open")
    s.cmdSocketDump(1)
    gap(s)
    s.cmdSocketDump(3)
    gap(s)
    s.cmdSocketDump(4)
    s.runSeconds(1)


if __name__ == '__main__':
    main()
