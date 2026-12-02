# Scenario A: one client node, one server.
# node 1 ports 10 and 11 -> node 3 port 41 (ONE listener, accepted twice).
from p4common import *


def main():
    s = setup()

    banner("SCENARIO A: 1:10 (A1) and 1:11 (A2) -> 3:41, one listener accepted twice")
    s.cmdStreamServer(3, 41, readChunk=19)
    gap(s)
    s.cmdStreamClient(1, 10, 3, 41, "A1", writeChunk=31, readChunk=7)
    gap(s)
    s.cmdStreamClient(1, 11, 3, 41, "A2", writeChunk=31, readChunk=19)
    s.runSeconds(8)

    banner("both connections established and accepted BEFORE either transfer starts")
    s.cmdSocketDump(3)
    gap(s)
    s.cmdSocketDump(1)
    gap(s)

    banner("start both transfers (overlapping progress)")
    s.cmdStreamStart(1, 10)
    gap(s)
    s.cmdStreamStart(1, 11)
    showRoutes(s, 1.5)
    s.runSeconds(150)

    banner("after close: descriptors released, listener still open")
    s.cmdSocketDump(3)
    gap(s)
    s.cmdSocketDump(1)
    s.runSeconds(1)


if __name__ == '__main__':
    main()
