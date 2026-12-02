# Close isolation and capacity reuse (scenario A endpoints).
# I1 (1:10) is held open after its first validated message (test option);
# I2 (1:11) closes normally. Then I1 exchanges a second short message on the
# still-open socket, and a NEW connection reuses the freed capacity on the
# same, still-open listener.
from p4common import *


def main():
    s = setup()

    banner("CLOSE ISOLATION: 1:10 (I1, held open) and 1:11 (I2) -> 3:41")
    s.cmdStreamServer(3, 41, readChunk=19)
    gap(s)
    s.cmdStreamClient(1, 10, 3, 41, "I1", writeChunk=31, readChunk=7, hold=True)
    gap(s)
    s.cmdStreamClient(1, 11, 3, 41, "I2", writeChunk=31, readChunk=19)
    s.runSeconds(8)
    s.cmdSocketDump(3)
    gap(s)

    banner("start both; I2 closes after its echo, I1 stays open")
    s.cmdStreamStart(1, 10)
    gap(s)
    s.cmdStreamStart(1, 11)
    s.runSeconds(100)

    banner("I2 is closed and its descriptors freed; I1 and the listener are still open")
    s.cmdSocketDump(3)
    gap(s)
    s.cmdSocketDump(1)
    gap(s)

    banner("second short newline-terminated message on the still-open I1 socket (40 bytes, tag J1)")
    s.cmdStreamSend(1, 10, "J1", 40)
    s.runSeconds(45)

    banner("capacity reuse: a NEW connection 1:11 (I3) to the same listener after cleanup")
    s.cmdSocketDump(3)
    gap(s)
    s.cmdSocketDump(1)
    gap(s)
    s.cmdStreamClient(1, 11, 3, 41, "I3", writeChunk=31, readChunk=7)
    s.runSeconds(5)
    s.cmdSocketDump(3)
    gap(s)
    s.cmdStreamStart(1, 11)
    s.runSeconds(90)

    banner("final state")
    s.cmdSocketDump(3)
    gap(s)
    s.cmdSocketDump(1)
    s.runSeconds(1)


if __name__ == '__main__':
    main()
