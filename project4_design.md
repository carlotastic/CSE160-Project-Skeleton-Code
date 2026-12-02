<style>body { font-size: 11.8px; line-height: 1.32; } h1 { font-size: 18px; margin: 0 0 5px; } h2 { font-size: 13.5px; margin: 8px 0 2px; border: none; } ul { margin: 2px 0; padding-left: 16px; } li { margin: 1px 0; } pre { margin: 3px 0; padding: 4px 6px; font-size: 10.4px; } p { margin: 2px 0; }</style>

# Project 4 Design: Stream Sockets and Concurrent Connections

## Socket-to-transport mapping
```
 Node.nc (echo client/server) --Transport (sockets)--> SocketP --TCP--> TransportP --IP--> DV / ND / LinkLayer
   fd 1..10, signed results       descriptor table          conns[4]: buffers, seq numbers, timers
```
- A descriptor is an index+1 into a 10-entry table in `SocketP`. An entry holds only identity and bookkeeping: state,
  generation, local/remote address and port, and `conn`, the index of the **one** transport record that owns the stream.
  Sequence numbers, the 128-byte send/receive buffers, windows and timers exist only in that record, so nothing is
  duplicated or kept in sync. The descriptor is never sent; segments are matched by the full tuple.
- `write` -> `TCP.write` copies the accepted prefix into the record's send buffer. `read` -> `TCP.read` consumes bytes,
  which is what reopens the advertised window. `connect` -> `TCP.connect` (SYN). `close` -> `TCP.close` (queued data, then FIN).
- Results are one signed convention: `>0` bytes or fd, `0` OK or a zero-length request, `<0` = `EWOULDBLOCK, EOF, EBADF,
  EINVAL, EADDRINUSE, ENORES, ECONNFAIL`. An empty buffer is `EWOULDBLOCK`; `EOF` needs the peer's FIN (`finRcvd`) **and**
  an empty buffer. Slow operations finish through events: `connectDone`, `acceptReady`, `connFailed`, `closeDone`.

## Listener and accepted sockets (table-scanning acceptance, design choice B)
- A listener is a descriptor in `LISTEN` with a backlog. It has **no** transport record (Project 3's listener used a full
  record with 256 bytes of buffers).
- A SYN that matches no record asks the socket layer (`TCP.incoming`). It is admitted only if a listener owns the port,
  the listener has fewer than `backlog` un-accepted connections, and a descriptor and a transport record are free. The
  descriptor is **reserved then** (`HANDSHAKING`, owner = listener). Otherwise nothing is allocated and the client
  retries (Project 3 behavior), so a reported connection always has its resources and nothing is overwritten.
- `SYN_RCVD -> ESTABLISHED` is the only transition that marks the entry `READY_TO_ACCEPT` and records a completion
  number. A duplicate SYN or repeated final ACK matches the existing record by tuple and cannot re-queue it. Data that
  arrives before `accept` waits in the record's buffer (the window limits it).
- `accept(listenFd)` scans the table for this listener's `READY` entry with the **oldest** completion (FIFO), marks it
  `CONNECTED` and returns its fd. It sends nothing and never waits: none ready -> `EWOULDBLOCK`. The listener is untouched.
- An accepted socket inherits local address and port 41. Two accepted sockets differ by remote tuple, and
  `findExact(localPort, remoteAddr, remotePort)` routes every segment, so clients 1:10 and 4:10 never share data.
- Closing a listener drops only its un-accepted entries; accepted sockets are separate entries and keep running.
- Scanning was chosen over a ready queue because the states already live in the table: no second structure to bound,
  no duplicate-entry risk, and with 10 entries a scan is trivial. The capacity limit is simply "count entries".

## Partial I/O
- Client: each pass generates up to `writeChunk` bytes **from the current offset** (`msgByte(tag, len, i)`), calls `write`,
  and advances by the returned count only. A partial or would-block write leaves the suffix to be regenerated next
  pass: nothing is repeated or skipped, and the app never keeps a pointer into transport memory.
- Reads return any available prefix (7 then 4 bytes, etc.). The checker compares each byte with `msgByte` at
  `echoOff`; the message is complete when `echoOff == length` (the LF is byte `length-1`), whatever the read boundaries.
- Server: 32-byte pending-echo buffer per socket. Flush the unaccepted suffix first; read only when it is empty; echo
  exactly the bytes read. A partial echo write keeps the suffix (`accepted=5`, 4 flushed later). Newlines are parsed per socket.

## Fair, non-blocking scheduling and isolation
- One 100 ms app timer. Each pass: accept whatever is ready (bounded), then visit every socket in **rotating
  round-robin order** with at most 3 read/write attempts each. A would-block just ends that socket's turn.
- Clients read while still writing, so the reverse direction never fills and stalls both ends.
- Pausing reads on one socket stops only its app reads. Its receive buffer fills, its window goes to 0, its sender
  probes. Other sockets have their own records, buffers and app state and keep going (P4 finished while P1 was paused).
- Close: the client closes only after a verified echo; writes are then refused, reads continue until EOF; the fd is
  freed at `closeDone`. Every table reuse bumps a generation number and the app ignores records whose `(fd, gen)` changed.

## Capacities
10 descriptors per node (16 B each), 4 transport records (128 B + 128 B buffers each), backlog 1..4 per listener
(server uses 2), 32-byte echo buffer per accepted socket. Required server: 3 descriptors, 2 records.
