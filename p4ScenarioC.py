# Scenario C: two client nodes, one server.
# node 1 port 10 and node 4 port 10 -> node 3 port 41. Both clients use local
# port 10, so a lookup by source port alone would mix them up.
from p4common import *


def main():
    s = setup()

    banner("SCENARIO C: 1:10 (C1) and 4:10 (C4) -> 3:41, same client port on different nodes")
    s.cmdStreamServer(3, 41, readChunk=19)
    gap(s)
    s.cmdStreamClient(1, 10, 3, 41, "C1", writeChunk=31, readChunk=7)
    gap(s)
    s.cmdStreamClient(4, 10, 3, 41, "C4", writeChunk=20, readChunk=19)
    s.runSeconds(8)

    banner("both connections established and accepted BEFORE either transfer starts")
    s.cmdSocketDump(3)
    gap(s)

    banner("start both transfers (overlapping progress)")
    s.cmdStreamStart(1, 10)
    gap(s)
    s.cmdStreamStart(4, 10)
    showRoutes(s, 1.5)
    s.runSeconds(150)

    banner("after close: descriptors released, listener still open")
    s.cmdSocketDump(3)
    gap(s)
    s.cmdSocketDump(1)
    gap(s)
    s.cmdSocketDump(4)
    s.runSeconds(1)


if __name__ == '__main__':
    main()
