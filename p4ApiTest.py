# Socket API checks:
#  1) local calls on node 1: invalid descriptor, occupied-port bind, bad
#     addresses, wrong-state calls, accept would-block, descriptor-table exhaustion
#  2) acceptance bookkeeping on node 3: accepts paused, two handshakes complete
#     and WAIT as READY_TO_ACCEPT, a third SYN is refused by the backlog, a client
#     sends before it is accepted, then accept returns each connection once (FIFO)
#  3) closing the listener leaves accepted sockets running
#  4) connection failure (no listener on the port) -> ECONNFAIL
from p4common import *


def main():
    s = setup()

    banner("1) local socket API checks on node 1 (no packets)")
    s.cmdSocketTest(1)
    s.runSeconds(1)
    s.cmdSocketDump(1)
    gap(s)

    banner("2) accept bookkeeping: listener 3:41 backlog=2 with accept() PAUSED")
    s.cmdStreamServer(3, 41, readChunk=19, backlog=2)
    gap(s)
    s.cmdStreamPause(3, 41, 0, 0)        # remoteNode 0 = the listener's accepts
    gap(s)
    s.cmdStreamClient(1, 10, 3, 41, "K1", writeChunk=31, readChunk=7)
    gap(s)
    s.cmdStreamClient(1, 11, 3, 41, "K2", writeChunk=31, readChunk=19)
    gap(s)
    s.cmdStreamClient(4, 10, 3, 41, "K4", writeChunk=31, readChunk=7)   # 3rd: backlog is full
    s.runSeconds(6)

    banner("two handshakes done but NOT accepted (READY_TO_ACCEPT); the 3rd SYN was refused by the backlog")
    s.cmdSocketDump(3)
    gap(s)

    banner("K1 starts sending BEFORE the server accepts: its bytes wait in the connection's receive buffer")
    s.cmdStreamStart(1, 10)
    s.runSeconds(5)
    s.cmdSocketDump(3)
    gap(s)

    banner("resume accept(): each ready connection is returned exactly once, oldest first")
    s.cmdStreamResume(3, 41, 0, 0)
    s.runSeconds(10)
    s.cmdSocketDump(3)
    gap(s)

    banner("start K2 and K4")
    s.cmdStreamStart(1, 11)
    gap(s)
    s.cmdStreamStart(4, 10)
    s.runSeconds(10)

    banner("3) close the LISTENER while three accepted sockets are mid-transfer")
    s.cmdStreamStop(3, 41)
    gap(s)
    s.cmdSocketDump(3)
    s.runSeconds(150)

    banner("accepted sockets finished normally; listener is gone")
    s.cmdSocketDump(3)
    gap(s)

    banner("4) connection failure: 1:12 -> 3:41 now has no listener (SYN ignored, retries, ECONNFAIL)")
    s.cmdStreamClient(1, 12, 3, 41, "F1")
    s.runSeconds(40)
    s.cmdSocketDump(1)
    s.runSeconds(1)


if __name__ == '__main__':
    main()
