#ANDES Lab - University of California, Merced
#Author: UCM ANDES Lab
#$Author: abeltran2 $
#$LastChangedDate: 2014-08-31 16:06:26 -0700 (Sun, 31 Aug 2014) $
#! /usr/bin/python
import sys
from TOSSIM import *
from CommandMsg import *

class TestSim:
    moteids=[]
    # COMMAND TYPES
    CMD_PING = 0
    CMD_NEIGHBOR_DUMP = 1
    CMD_ROUTE_DUMP=3
    CMD_TTL_PING = 7
    CMD_TEST_CLIENT = 4
    CMD_TEST_SERVER = 5
    CMD_CLIENT_CLOSE = 8
    CMD_DROP_RULE = 10
    CMD_PAUSE = 11
    CMD_RESUME = 12
    # Project 4 stream sockets
    CMD_STREAM_SERVER = 13
    CMD_STREAM_CLIENT = 14
    CMD_STREAM_START = 15
    CMD_STREAM_SEND = 16
    CMD_STREAM_CLOSE = 17
    CMD_SOCKET_TEST = 18
    CMD_SOCKET_DUMP = 19
    CMD_STREAM_STOP = 20
    WNDUPDATE = 128

    # TCP flag values (same as tcp.h), for drop rules
    SYN = 1
    ACK = 2
    FIN = 4
    DATA = 8

    # CHANNELS - see includes/channels.h
    COMMAND_CHANNEL="command";
    GENERAL_CHANNEL="general";

    # Project 1
    NEIGHBOR_CHANNEL="neighbor";
    FLOODING_CHANNEL="flooding";

    # Project 2
    ROUTING_CHANNEL="routing";

    # Project 3
    TRANSPORT_CHANNEL="transport";
    TCP_DETAIL_CHANNEL="tcpdetail";
    CWND_CHANNEL="cwnd";

    # Project 4
    SOCKET_CHANNEL="Project4Sockets";
    APP_CHANNEL="Project4App";

    # Personal Debuggin Channels for some of the additional models implemented.
    HASHMAP_CHANNEL="hashmap";

    # Initialize Vars
    numMote=0

    def __init__(self):
        self.t = Tossim([])
        self.r = self.t.radio()

        #Create a Command Packet
        self.msg = CommandMsg()
        self.pkt = self.t.newPacket()
        self.pkt.setType(self.msg.get_amType())

    # Load a topo file and use it.
    def loadTopo(self, topoFile):
        print 'Creating Topo!'
        # Read topology file.
        topoFile = 'topo/'+topoFile
        f = open(topoFile, "r")
        self.numMote = int(f.readline());
        print 'Number of Motes', self.numMote
        for line in f:
            s = line.split()
            if s:
                print " ", s[0], " ", s[1], " ", s[2];
                self.r.add(int(s[0]), int(s[1]), float(s[2]))
                if not int(s[0]) in self.moteids:
                    self.moteids=self.moteids+[int(s[0])]
                if not int(s[1]) in self.moteids:
                    self.moteids=self.moteids+[int(s[1])]

    # Load a noise file and apply it.
    def loadNoise(self, noiseFile):
        if self.numMote == 0:
            print "Create a topo first"
            return;

        # Get and Create a Noise Model
        noiseFile = 'noise/'+noiseFile;
        noise = open(noiseFile, "r")
        for line in noise:
            str1 = line.strip()
            if str1:
                val = int(str1)
            for i in self.moteids:
                self.t.getNode(i).addNoiseTraceReading(val)

        for i in self.moteids:
            print "Creating noise model for ",i;
            self.t.getNode(i).createNoiseModel()

    def bootNode(self, nodeID):
        if self.numMote == 0:
            print "Create a topo first"
            return;
        self.t.getNode(nodeID).bootAtTime(1333*nodeID);

    def bootAll(self):
        i=0;
        for i in self.moteids:
            self.bootNode(i);

    def moteOff(self, nodeID):
        self.t.getNode(nodeID).turnOff();

    def moteOn(self, nodeID):
        self.t.getNode(nodeID).turnOn();
    
     # run until `secs` seconds of SIMULATED time have passed
    def runSeconds(self, secs):
        end = self.t.time() + secs * self.t.ticksPerSecond()
        while self.t.time() < end:
            self.t.runNextEvent()

    # cut both radio directions of a link (both nodes stay ON)
    def linkOff(self, a, b):
        self.r.remove(a, b)
        self.r.remove(b, a)

    # restore both radio directions of a link
    def linkOn(self, a, b, gain=-54.0):
        self.r.add(a, b, gain)
        self.r.add(b, a, gain)

    def run(self, ticks):
        for i in range(ticks):
            self.t.runNextEvent()

    # Rough run time. tickPerSecond does not work.
    def runTime(self, amount):
        self.run(amount*1000)

    # Generic Command
    def sendCMD(self, ID, dest, payloadStr):
        self.msg.set_dest(dest);
        self.msg.set_id(ID);
        self.msg.setString_payload(payloadStr)

        self.pkt.setData(self.msg.data)
        self.pkt.setDestination(dest)
        self.pkt.deliver(dest, self.t.time()+5)

    def ping(self, source, dest, msg):
        self.sendCMD(self.CMD_PING, source, "{0}{1}".format(chr(dest),msg));
    
    def pingTTL(self, source, dest, ttl, msg):
        self.sendCMD(self.CMD_TTL_PING, source, "{0}{1}{2}".format(chr(dest), chr(ttl), msg))

    # ---- Project 4: stream-socket echo application ----
    # (Project 3's cmdTestServer / cmdTestClient / cmdClientClose drove the
    # transport directly; Project 4 requires the app to use sockets, so they
    # were replaced by the commands below.)

    # create, bind and listen on node:port, then echo every accepted connection.
    # readChunk = server read() size (<= 32), backlog = most un-accepted connections.
    def cmdStreamServer(self, node, port, readChunk=19, backlog=2):
        self.sendCMD(self.CMD_STREAM_SERVER, node, chr(port) + chr(readChunk) + chr(backlog))

    # create + bind node:localPort, start connecting to serverNode:serverPort, and
    # prepare a `length`-byte message tagged `tag` (2 printable chars) plus its echo checker.
    # writeChunk / readChunk = largest write() offer / read() buffer (<= 32).
    # hold=True keeps the connection open after the first echo (close-isolation test).
    def cmdStreamClient(self, node, localPort, serverNode, serverPort, tag,
                        writeChunk=31, readChunk=7, length=256, hold=False):
        tag = (tag + "XX")[:2]
        self.sendCMD(self.CMD_STREAM_CLIENT, node,
                     chr(localPort) + chr(serverNode) + chr(serverPort) + tag +
                     chr(writeChunk) + chr(readChunk) +
                     chr(length >> 8) + chr(length & 0xFF) + chr(1 if hold else 0))

    # release a prepared client: it starts sending once it is established
    def cmdStreamStart(self, node, localPort):
        self.sendCMD(self.CMD_STREAM_START, node, chr(localPort))

    # another newline-terminated message on a held-open client (it closes after this one)
    def cmdStreamSend(self, node, localPort, tag, length):
        tag = (tag + "XX")[:2]
        self.sendCMD(self.CMD_STREAM_SEND, node,
                     chr(localPort) + tag + chr(length >> 8) + chr(length & 0xFF))

    # close a held-open client
    def cmdStreamClose(self, node, localPort):
        self.sendCMD(self.CMD_STREAM_CLOSE, node, chr(localPort))

    # pause / resume app reads on ONE accepted socket at `node`, named by its tuple
    # (node:localPort <- remoteNode:remotePort). remoteNode=0 pauses accept() itself.
    def cmdStreamPause(self, node, localPort, remoteNode, remotePort):
        self.sendCMD(self.CMD_PAUSE, node, chr(localPort) + chr(remoteNode) + chr(remotePort))

    def cmdStreamResume(self, node, localPort, remoteNode, remotePort):
        self.sendCMD(self.CMD_RESUME, node, chr(localPort) + chr(remoteNode) + chr(remotePort))

    # local socket API checks (invalid fd, occupied port, table exhaustion, ...)
    def cmdSocketTest(self, node):
        self.sendCMD(self.CMD_SOCKET_TEST, node, "t")

    # print node's descriptor table
    def cmdSocketDump(self, node):
        self.sendCMD(self.CMD_SOCKET_DUMP, node, "d")

    # close the listener on node:port (accepted sockets keep running)
    def cmdStreamStop(self, node, port):
        self.sendCMD(self.CMD_STREAM_STOP, node, chr(port))

    # TEST ONLY: at `node`, drop the next `count` forwarded TCP packets with these flags.
    # value = seq for DATA/SYN/FIN, or the ack number for a pure ACK. src = 0 means any sender.
    def setDrop(self, node, flags, value, src=0, count=1):
        self.sendCMD(self.CMD_DROP_RULE, node,
                     chr(src) + chr(flags) + chr(value >> 8) + chr(value & 0xFF) + chr(count))

    def neighborDMP(self, destination):
        self.sendCMD(self.CMD_NEIGHBOR_DUMP, destination, "neighbor command");

    def routeDMP(self, destination):
        self.sendCMD(self.CMD_ROUTE_DUMP, destination, "routing command");

    def addChannel(self, channelName, out=sys.stdout):
        print 'Adding Channel', channelName;
        self.t.addChannel(channelName, out);

    # TOSSIM caches each dbg() call site's outputs and only rebuilds that cache
    # inside addChannel (sim_log_commit_change), so t.removeChannel alone has no
    # visible effect. Adding a throw-away channel afterwards makes it take effect.
    def removeChannel(self, channelName, out=sys.stdout):
        self.t.removeChannel(channelName, out)
        if not hasattr(self, '_devnull'):
            self._devnull = open('/dev/null', 'w')
        self.t.addChannel("__flush__", self._devnull)

def main():
    s = TestSim();
    s.runTime(10);
    s.loadTopo("long_line.topo");
    s.loadNoise("no_noise.txt");
    s.bootAll();
    s.addChannel(s.COMMAND_CHANNEL);
    s.addChannel(s.GENERAL_CHANNEL);

    s.runTime(20);
    s.ping(1, 2, "Hello, World");
    s.runTime(10);
    s.ping(1, 3, "Hi!");
    s.runTime(20);

if __name__ == '__main__':
    main()
