# CSE160 Project 4: Stream Sockets and Concurrent Connections

## How to run
Run inside the TinyOS Docker container, in the project folder:

```bash
make micaz sim                                        # build after changing any .nc or .h file
python p4ScenarioA.py > test_output/p4_scenarioA.txt  # one script per test, see "Tests" below
```
Optional environment overrides for every `p4*.py` script: `P4_SEED=<n>` (random seed, default 1) and
`P4_NOISE=<file in noise/>` (default `no_noise.txt`).

## What we added (on top of Projects 1-3)
| File | Change |
|---|---|
| `lib/interfaces/Transport.nc` | the supplied socket interface, now with signed results and events (below) |
| `lib/modules/SocketC.nc`, `SocketP.nc` | **new** socket layer: descriptor table, listeners, acceptance bookkeeping |
| `includes/socket.h` | descriptor record, result codes, socket states, capacities |
| `lib/interfaces/TCP.nc`, `lib/modules/TransportP.nc` | Project 3 transport, adapted (see "Transport changes") |
| `Node.nc`, `NodeC.nc` | the echo server + client app; uses **only** `Transport` (sockets) |
| `CommandHandler.nc`, `CommandHandlerP.nc`, `includes/command.h` | stream commands 13-20, tuple-based pause/resume |
| `TestSim.py` | Python test-driver commands, `Project4Sockets` / `Project4App` channels, `removeChannel` fix |
| `topo/p4star.topo`, `p4common.py`, `p4*.py` | topology and test scripts |

Layering: `Node (app) -> Transport (SocketC/SocketP) -> TCP (TransportC/TransportP) -> IP -> DV/ND -> LinkLayer`.
The app never calls `TCP` or `IP` for application data, and never sees transport buffers.

## Socket interface (`lib/interfaces/Transport.nc`)
Descriptors are local handles `1..MAX_NUM_OF_SOCKETS` (index + 1 into the node's table; `0 = NULL_SOCKET`).
They are never sent on the wire. All results are `sock_res_t` (`int16_t`).

| Supplied operation | Our signature | Result |
|---|---|---|
| `socket()` | `sock_res_t socket()` | new fd `> 0`, or `SOCK_ENORES` |
| `bind(fd, addr)` | `sock_res_t bind(socket_t fd, socket_addr_t *addr)` | `SOCK_OK`, `EINVAL`, `EADDRINUSE`, `EBADF` |
| `listen(fd)` | `sock_res_t listen(socket_t fd, uint8_t backlog)` (backlog added) | `SOCK_OK`, `EINVAL`, `EBADF` |
| `accept(fd)` | `sock_res_t accept(socket_t fd)` | new connected fd `> 0`, or `EWOULDBLOCK`, `EINVAL`, `EBADF` |
| `connect(fd, addr)` | `sock_res_t connect(socket_t fd, socket_addr_t *addr)` | `SOCK_OK` = handshake **started**; then `connectDone` |
| `write(fd, buf, len)` | `sock_res_t write(socket_t fd, uint8_t *buf, uint16_t len)` | bytes accepted `> 0`, `0` for len 0, `EWOULDBLOCK`, `EINVAL`, `ECONNFAIL`, `EBADF` |
| `read(fd, buf, len)` | `sock_res_t read(socket_t fd, uint8_t *buf, uint16_t len)` | bytes read `> 0`, `0` for len 0, `EWOULDBLOCK`, `EOF`, `EINVAL`, `ECONNFAIL`, `EBADF` |
| `close(fd)` | `sock_res_t close(socket_t fd)` | `SOCK_INPROGRESS` (connected: graceful close started) or `SOCK_OK` (freed now) |
| `release(fd)` | `sock_res_t release(socket_t fd)` | hard close: frees now, drops the record (no FIN) |
| `receive(pack*)` | removed | IP hands segments straight to `TransportP`; sockets never see packets |

Events: `connectDone(fd, SOCK_OK | SOCK_ECONNFAIL)`, `acceptReady(listenFd)` ("try accept"),
`connFailed(fd)` (open connection broke), `closeDone(fd, SOCK_OK | SOCK_ECONNFAIL)` (descriptor is now invalid).
Helpers: `state(fd)`, `generation(fd)`, `getAddrs(fd, local, remote)`, `resultName(r)`, `dump()`.

### Result convention (one convention for every call)
`> 0` = bytes transferred or a new descriptor. `0` = `SOCK_OK`, or a **zero-length** read/write (never EOF). `< 0` =

| Code | Value | Meaning |
|---|---|---|
| `SOCK_EWOULDBLOCK` | -1 | temporary: no data yet / no send space / nothing to accept / still connecting. Retry later. |
| `SOCK_EOF` | -2 | `read`: the peer closed its direction **and** every earlier byte was consumed |
| `SOCK_EBADF` | -3 | invalid descriptor: out of range, free, or reserved for `accept` and not yet returned |
| `SOCK_EINVAL` | -4 | invalid state for the call (e.g. write after close, read on a listener) or invalid argument/address/port |
| `SOCK_EADDRINUSE` | -5 | `bind`: another socket owns the local port |
| `SOCK_ENORES` | -6 | descriptor table or transport records exhausted |
| `SOCK_ECONNFAIL` | -7 | the connection failed (8 retransmissions with no answer) |
| `SOCK_INPROGRESS` | +1 | `close` only: graceful close started, `closeDone` follows |

Valid addresses: `bind` takes this node's id and a port `1..254` (255 is reserved). `connect` takes a node `1..254`
other than this node and a port `1..254`. Every client binds explicitly (ephemeral ports are not implemented).

### Socket states (`includes/socket.h`)
`FREE, ALLOCATED, BOUND, LISTEN, CONNECTING, HANDSHAKING, READY_TO_ACCEPT, CONNECTED, CLOSING, FAILED`.
`HANDSHAKING / READY_TO_ACCEPT / CONNECTED` are the acceptance bookkeeping of a connection that arrived at a listener.
They are separate from the transport states (`SYN_RCVD, ESTABLISHED, ...`): a `READY_TO_ACCEPT` socket's record is
already `ESTABLISHED`.

### When a descriptor becomes invalid
- Unbound, bound, failed or listening socket: `close()` returns `SOCK_OK` and the fd is free immediately.
- Connected socket: `close()` returns `SOCK_INPROGRESS`. Writes are refused from then on (`EINVAL`), reads keep working
  (buffered bytes, then `EOF`). The fd stays valid until `closeDone`, which fires when the transport record is released
  (server: after the final ACK of `LAST_ACK`; client: after `TIME_WAIT`, ~12 s). Then it is free.
- Connection failure: the fd moves to `FAILED`; calls return `ECONNFAIL` until the app calls `close()`.
- Every reuse of a table entry increments its **generation**; the app stores `(fd, gen)` and ignores a record whose
  generation changed, so a late timer can never act on a reused slot.

## Capacities
| Resource | Capacity | Where | When exhausted |
|---|---|---|---|
| Descriptor table | **10 per node** (`MAX_NUM_OF_SOCKETS`) | `SocketP socks[]`, 16 B each, no buffers | `socket()` -> `ENORES`; an incoming SYN is ignored (client retries) |
| Transport connection records | **4 per node** (`MAX_CONNECTIONS`) | `TransportP conns[]`, 128 B send + 128 B receive buffer each | `connect()` -> `ENORES`; an incoming SYN is ignored (client retries) |
| Connections waiting for accept | **backlog per listener, 1..4** (`SOCK_MAX_BACKLOG`); our server uses **2** | counted over `HANDSHAKING` + `READY_TO_ACCEPT` entries | SYN ignored ("backlog full"), the client retransmits it |
| Listener | 1 descriptor, **no** transport record | `SocketP` only | |
| App records | 4 clients, 10 accepted sockets per node; 32-byte echo buffer per accepted socket | `Node.nc` | |

A new connection needs a free transport record **and** a free descriptor **and** backlog room, all checked when the
SYN arrives, **before** anything is allocated. A completed handshake therefore always has its descriptor already
reserved, `accept()` can never fail for lack of space, and nothing existing is ever overwritten. Refusing a SYN is
Project 3's documented behavior: no record is made, the client retries every ~3 s and fails after 8 tries.

Server node in the required tests: 1 listener + 2 accepted = 3 of 10 descriptors, 2 of 4 records.

## Transport changes (Project 3 -> 4)
- **Listeners moved to the socket layer.** A SYN with no matching record asks the socket layer (`TCP.incoming`),
  which checks listener, backlog and descriptor space and reserves the descriptor. A refused SYN creates nothing.
- **Full-tuple demultiplexing** (local port, remote node, remote port) for every segment, so several accepted
  sockets share port 41 and clients on different nodes can both use port 10.
- **No automatic close.** A FIN sets `finRcvd` and moves to `CLOSE_WAIT`; `read()` reports `EOF` after the buffered
  bytes; the app decides when to `close()` (-> `LAST_ACK`). Writes are allowed in `CLOSE_WAIT`.
- A failed half-open record (`SYN_RCVD`) is now reported, so its reserved descriptor is freed.
- A data segment carrying the handshake ACK number completes `SYN_RCVD` (if the pure ACK was lost).
- `TIME_WAIT` keeps a record that still has unread bytes. `TCP.abort` added (listener close / `release`).
- Per-segment TX/RX logs moved to the `tcpdetail` channel; `transport` keeps state changes, timeouts and discards.
- Unchanged: 11 data bytes per 28-byte packet, 128-byte buffers, 44-byte send window, Go-Back-N, zero-window probes.

## Application (Node.nc)
One 100 ms timer drives everything. Each pass does a bounded amount of work for every socket, in rotating
(round-robin) order: at most 3 read/write attempts per socket, then return. A would-block on one socket never stops
the others.
- **Client**: tries a write of up to `writeChunk` bytes generated from the current offset, advances **only by the
  returned count**, and in the same pass reads up to `readChunk` bytes of echo and checks each byte against the
  generator. After the full echo is verified it calls `close()` (and checks that a write after close is refused),
  keeps reading until `EOF`, and reports `SUCCESS` at `closeDone` only if: every byte matched, the count is exact, EOF
  was seen and the close was graceful.
- **Server**: per accepted socket, a 32-byte pending-echo buffer. First flush any unaccepted echo suffix; read more
  only when it is empty; echo exactly the bytes read on the same socket; on `EOF` with nothing pending, `close()`.
  It prints every read with node, fd and tuple, and tracks newlines per socket (a newline can be anywhere in a read).
- **Pause**: reads on one accepted socket can be paused by its tuple; transport keeps ACKing and other sockets run.

## Message construction
Each connection sends one message of `length` bytes (default **256**) built from a 2-character tag:
byte `i` (0-based) of the message is
- `'\n'` (LF, 10) if `i == length - 1` (the only newline in the message), otherwise
- with `p = i % 8` and `base = i - p`: `p=0,1` -> the tag characters, `p=2` -> `'@'`, `p=3..6` -> `base` as 4 decimal
  digits, `p=7` -> `' '`.

So the 256-byte message with tag `A1` is exactly 32 eight-byte cells (no NUL is sent):
```
A1@0000 A1@0008 A1@0016 A1@0024 ... A1@0232 A1@0240 A1@0248\n
```
Every cell names its own byte offset, so a printed chunk shows where it is in the stream, and any truncation,
repetition or mixing between sockets is visible. The checker regenerates the expected byte for each offset (no
256-byte buffer per endpoint). A segment carries at most 11 data bytes, so 256 bytes need at least 24 data segments in
each direction, and the message is twice the 128-byte transport buffers. Tags used: A1/A2 (scenario A), B1/B2 (B), C1/C4 (C), P1/P4 (pause), I1/I2/I3 + follow-up
**J1, 40 bytes** = `J1@0000 J1@0008 J1@0016 J1@0024 J1@0032\n` (close isolation), K1/K2/K4/F1 (API test).

## Topology and noise
`topo/p4star.topo`: bidirectional links 1-2, 2-3, 2-4 (gain -54.0), nothing else; node 2 forwards, every client/server
pair is two hops apart. Noise `no_noise.txt`, seed 1. Each script waits 60 s for neighbor discovery + DV, pings
1->3, 1->4, 4->3 with the routing channel on, and prints node 1's routing table before any socket starts.

## Test commands (TestSim.py)
| Python | Payload / meaning |
|---|---|
| `cmdStreamServer(node, port, readChunk=19, backlog=2)` | socket + bind + listen, then echo every accepted connection |
| `cmdStreamClient(node, localPort, serverNode, serverPort, tag, writeChunk=31, readChunk=7, length=256, hold=False)` | socket + bind + connect; prepares generator and checker. Twice on one node = two independent connections |
| `cmdStreamStart(node, localPort)` | release a prepared client (waits for its connection if needed, never blocks) |
| `cmdStreamPause(node, localPort, remoteNode, remotePort)` / `cmdStreamResume(...)` | pause/resume app reads on ONE accepted socket by its tuple. `remoteNode=0` pauses `accept()` |
| `cmdStreamSend(node, localPort, tag, length)` | follow-up message on a client held open with `hold=True` (closes after it) |
| `cmdStreamClose(node, localPort)` | close a held-open client |
| `cmdStreamStop(node, port)` | close the listener (accepted sockets keep running) |
| `cmdSocketTest(node)` / `cmdSocketDump(node)` | local API checks / print the descriptor table |

Chunk sizes are capped at 32. Project 3's `cmdTestServer/cmdTestClient/cmdClientClose` drove the transport directly and
were retired (the app must use sockets), so the old `p3*.py` scripts no longer apply to this build.
Debug channels: `Project4Sockets` (socket calls, accept bookkeeping, EOF, errors), `Project4App` (printed text, byte
counts, summaries), `transport` (state changes, timeouts), `tcpdetail` (every segment).

## Command sequences
Every script: `setup()` (above), then commands 0.5 s apart (TestSim reuses one command packet).

| Script / output | Sequence |
|---|---|
| **A** `p4ScenarioA.py` -> `p4_scenarioA.txt` | `cmdStreamServer(3,41,19)`; `cmdStreamClient(1,10,3,41,"A1",31,7)`; `cmdStreamClient(1,11,3,41,"A2",31,19)`; run 8 s; dump 3, 1; `cmdStreamStart(1,10)`; `cmdStreamStart(1,11)`; routing on 1.5 s; run 150 s; dump |
| **B** `p4ScenarioB.py` -> `p4_scenarioB.txt` | `cmdStreamServer(3,41,7)`; `cmdStreamServer(4,41,32)`; `cmdStreamClient(1,10,3,41,"B1",13,19)`; `cmdStreamClient(1,11,4,41,"B2",31,7)`; run 8 s; dump 1,3,4; start both; run 150 s; dump |
| **C** `p4ScenarioC.py` -> `p4_scenarioC.txt` | `cmdStreamServer(3,41,19)`; `cmdStreamClient(1,10,3,41,"C1",31,7)`; `cmdStreamClient(4,10,3,41,"C4",20,19)`; run 8 s; dump 3; start both; run 150 s; dump |
| **Pause** `p4Pause.py` -> `p4_pause.txt` | C endpoints (tags P1, P4); `cmdStreamPause(3,41,1,10)`; start both; run 25 s; dump 3, 1; run 50 s; dump 3; `cmdStreamResume(3,41,1,10)`; run 120 s |
| **Close isolation** `p4CloseIsolation.py` -> `p4_close_isolation.txt` | A endpoints, `"I1"` with `hold=True`, `"I2"` normal; start both; run 100 s; dump; `cmdStreamSend(1,10,"J1",40)`; run 45 s; dump; `cmdStreamClient(1,11,3,41,"I3")`; dump; start; run 90 s; dump |
| **API** `p4ApiTest.py` -> `p4_api_test.txt` | `cmdSocketTest(1)`; server 3:41 backlog 2; `cmdStreamPause(3,41,0,0)`; clients K1 (1:10), K2 (1:11), K4 (4:10); dump; start K1 before accept; dump; `cmdStreamResume(3,41,0,0)`; start K2, K4; `cmdStreamStop(3,41)`; run 150 s; `cmdStreamClient(1,12,3,41,"F1")` (no listener) |

## Results summary (seed 1, no_noise)
| Test | Result |
|---|---|
| A | node 3 accepts fd 2 (1:10) and fd 3 (1:11) on one listener fd 1, both local port 41; A1 and A2 `SUCCESS`, 256/256 bytes, 0 mismatches, EOF, graceful close; listener still open |
| B | node 3 fd 2 <- 1:10 and node 4 fd 2 <- 1:11 (same fd number on different nodes); B1, B2 `SUCCESS` 256/256 |
| C | node 3 fd 2 <- **1:10** and fd 3 <- **4:10** (same source port); C1, C4 `SUCCESS` 256/256, no mixed tags |
| Pause | paused socket reaches `unread=128` (window 0), client `unacked=128` + zero-window probes; P4 finishes while P1 is paused; after resume P1 finishes. Both `SUCCESS` |
| Close isolation | I2 closes, I1 stays open with the listener; second message J1 (40 B) echoed on I1 (296 B total, 2 lines); new I3 reuses node 3 **fd 2 with gen 2**; all `SUCCESS` |
| API | **28/28** local checks pass; 2 handshakes wait as `READY_TO_ACCEPT` (one with 55 unread bytes sent before accept); 3rd SYN refused by backlog, admitted after the accepts; accept returns fd 2, fd 3, then `WOULD_BLOCK`; listener closed mid-transfer, 3 accepted sockets still `SUCCESS`; port without listener -> `ECONNFAIL` |

Partial I/O seen in every run: client writes of 31 accepted 4 when the 128-byte send buffer fills, then 9/11 as ACKs
free space; would-block writes leave the offset unchanged; reads of 7/19 return any prefix (e.g. 7 then 4); server
echo writes partially accepted (`accepted=5`, suffix kept and flushed later).

Robustness: all six scripts also pass for seeds 2-8 (42 runs, every connection `SUCCESS`; the only failure is the
intended `F1`), and scenarios A and C pass with `some_noise.txt` and `meyer-heavy.txt`.
Even with no noise, nodes 1, 3 and 4 are hidden from each other and collide at node 2, so some segments are lost
(20-70 retransmission timeouts per run, no send-queue drops). Project 3's Go-Back-N recovers them. Every echo is still exact.

## Log excerpts
Scenario A: one listener, two accepted sockets with the same local port, both remembered before accept:
```
(3): node=3 fd=2 [3:41<->1:10] HANDSHAKING (reserved for listener fd=1, conn record 0, 1/2 pending)
(3): node=3 fd=2 [3:41<->1:10] READY_TO_ACCEPT (transport ESTABLISHED, waiting for accept on fd=1)
(3): node=3 fd=2 ACCEPT local=3:41 remote=1:10 (listener fd=1, conn record 0, 1 still pending)
(3): node=3 fd=3 ACCEPT local=3:41 remote=1:11 (listener fd=1, conn record 1, 0 still pending)
(3): node=3   fd=1 gen=1 LISTEN local=3:41 backlog=2 pending=0
(3): node=3   fd=2 gen=1 CONNECTED local=3:41 remote=1:10 conn=0 tcp=ESTABLISHED unread=0 unacked=0
(3): node=3   fd=3 gen=1 CONNECTED local=3:41 remote=1:11 conn=1 tcp=ESTABLISHED unread=0 unacked=0
```
Partial write and partial reads (scenario A):
```
(1): node=1 fd=1 [A1 1:10->3:41] WRITE requested=31 accepted=4 PARTIAL: offset 124->128, the 27-byte suffix is retried later (sent 128/256)
(1): node=1 fd=1 [A1 1:10->3:41] WRITE requested=31 -> WOULD_BLOCK (send buffer full), offset stays 128
(1): node=1 fd=1 [A1 1:10->3:41] WRITE requested=31 accepted=11 PARTIAL: offset 128->139, the 20-byte suffix is retried later (sent 139/256)
(1): node=1 fd=1 [A1 1:10->3:41] READ count=7 echo=7/256 "A1@0000"
(1): node=1 fd=1 [A1 1:10->3:41] READ count=4 echo=11/256 " A1@"
```
Interleaved progress, same client port on two nodes (scenario C):
```
(3): node=3 fd=2 [3:41<-1:10] RECV count=9 "6 C1@0024" ECHO accepted=9 (rx 31, echoed 31)
(3): node=3 fd=3 [3:41<-4:10] RECV count=11 "C4@0000 C4@" ECHO accepted=11 (rx 11, echoed 11)
(3): node=3 fd=3 [3:41<-4:10] RECV count=9 "0008 C4@0" ECHO accepted=9 (rx 20, echoed 20)
(4): node=4 fd=1 [C4 4:10->3:41] READ count=11 echo=11/256 "C4@0000 C4@"
```
Server partial echo write (close isolation, I3):
```
(3): node=3 fd=2 [3:41<-1:11] RECV count=9 "2 I3@0200" ECHO accepted=5 PARTIAL: suffix kept (rx 207, echoed 203)
(3): node=3 fd=2 [3:41<-1:11] ECHO flush requested=4 accepted=4 (echoed 207)
```
Data routed over two hops (1 -> 2 -> 3):
```
(1): Routing Packet - src: 1, dest: 3, seq: 12, next hop: 2, cost: 2
(2): Routing Packet - src: 1, dest: 3, seq: 12, next hop: 3, cost: 1
```
Would-block vs EOF and orderly close:
```
(1): node=1 fd=1 [A1 1:10->3:41] CONNECTED; checks: read(len 0)=0 write(len 0)=0 read(empty)=WOULD_BLOCK
(1): node=1 fd=1 [A1 1:10->3:41] ECHO_OK bytes=256 (message 1: content, order and count verified)
(1): node=1 fd=1 [A1 1:10->3:41] CLOSE -> INPROGRESS; write after close -> EINVAL (refused)
(3): node=3 fd=2 [3:41<-1:10] READ -> EOF (client closed after 256 bytes)
(3): node=3 fd=2 [3:41<-1:10] SUMMARY received=256 echoed=256 lines=1 partialEchoWrites=0 close=OK -> OK
(1): node=1 fd=1 [A1 1:10->3:41] READ -> EOF (server closed after the full echo)
(1): node=1 fd=1 [A1 1:10->3:41] SUMMARY sent=256 echoed=256 messages=1 mismatches=0 partialWrites=13 blockedWrites=208 EOF=yes close=OK -> SUCCESS
```
Pause isolation:
```
(3): node=3 fd=2 [3:41<-1:10] app reads PAUSED (transport keeps ACKing; other sockets unaffected)
(3): node=3   fd=2 gen=1 CONNECTED local=3:41 remote=1:10 conn=0 tcp=ESTABLISHED unread=128 unacked=0
(1): node=1   fd=1 gen=1 CONNECTED local=1:10 remote=3:41 conn=0 tcp=ESTABLISHED unread=0 unacked=128
(1): conn=0 ZERO WINDOW: sending 1-byte probe seq=229
(4): node=4 fd=1 [P4 4:10->3:41] SUMMARY sent=256 echoed=256 messages=1 mismatches=0 partialWrites=14 blockedWrites=108 EOF=yes close=OK -> SUCCESS
(3): node=3 fd=2 [3:41<-1:10] app reads RESUMED (transport keeps ACKing; other sockets unaffected)
(3): conn=0 window reopened to 19, sending update
(1): node=1 fd=1 [P1 1:10->3:41] SUMMARY sent=256 echoed=256 messages=1 mismatches=0 partialWrites=13 blockedWrites=90 EOF=yes close=OK -> SUCCESS
```
API checks (excerpt):
```
(1): node=1 APITEST write(fd=99) -> EBADF(-3), expected EBADF: PASS
(1): node=1 APITEST bind(b, this:200) [occupied port] -> EADDRINUSE(-5), expected EADDRINUSE: PASS
(1): node=1 APITEST accept(a) [nothing ready, returns at once] -> WOULD_BLOCK(-1), expected WOULD_BLOCK: PASS
(1): node=1 APITEST socket() with the table full -> ENORES(-6), expected ENORES: PASS
(1): node=1 APITEST done: 28/28 checks passed
(3): node=3 fd=1 SYN from 4:10: backlog full (2/2 waiting), ignored (client retries)
(3): node=3   fd=2 gen=1 READY_TO_ACCEPT local=3:41 remote=1:10 conn=0 tcp=ESTABLISHED unread=55 unacked=0
(3): node=3 fd=1 accept -> WOULD_BLOCK: no other completed connection waiting (listener stays open)
(1): node=1 fd=1 [F1 1:12->3:41] CONNECT FAILED (ECONNFAIL); read -> ECONNFAIL, write -> ECONNFAIL
```

## Notes
- TOSSIM's `removeChannel` has no effect until the next `addChannel` (it never rebuilds its output cache), which is why
  the Project 3 logs kept printing removed channels. `TestSim.removeChannel` adds a throw-away channel to apply it.
