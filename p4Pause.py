# Slow consumer isolation (scenario C endpoints).
# Pause app reads on ONE server socket (3:41 <- 1:10) until its 128-byte receive
# buffer fills; the other connection (3:41 <- 4:10, same remote port 10!) must
# keep going and finish. Then resume and the paused transfer finishes too.
from p4common import *


def main():
    s = setup()

    banner("PAUSE TEST (scenario C endpoints): 1:10 (P1) and 4:10 (P4) -> 3:41")
    s.cmdStreamServer(3, 41, readChunk=19)
    gap(s)
    s.cmdStreamClient(1, 10, 3, 41, "P1", writeChunk=31, readChunk=7)
    gap(s)
    s.cmdStreamClient(4, 10, 3, 41, "P4", writeChunk=31, readChunk=19)
    s.runSeconds(8)

    banner("pause app reads on the server socket 3:41<-1:10 ONLY (named by its full tuple)")
    s.cmdStreamPause(3, 41, 1, 10)
    gap(s)
    s.cmdSocketDump(3)
    gap(s)

    banner("start both transfers")
    s.cmdStreamStart(1, 10)
    gap(s)
    s.cmdStreamStart(4, 10)
    s.runSeconds(25)

    banner("while paused: 3:41<-1:10 has a full receive buffer (unread=128, window 0); 1:10 has a full send buffer")
    s.cmdSocketDump(3)
    gap(s)
    s.cmdSocketDump(1)
    s.runSeconds(50)

    banner("the other connection (4:10) finished while 1:10 stayed paused")
    s.cmdSocketDump(3)
    gap(s)

    banner("resume app reads on 3:41<-1:10")
    s.cmdStreamResume(3, 41, 1, 10)
    s.runSeconds(120)

    banner("both done")
    s.cmdSocketDump(3)
    gap(s)
    s.cmdSocketDump(1)
    s.runSeconds(1)


if __name__ == '__main__':
    main()
