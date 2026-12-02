<style>body { font-size: 11.5px; line-height: 1.32; } h1 { font-size: 18px; margin: 0 0 6px; } h2 { font-size: 13px; margin: 10px 0 3px; border: none; } p { margin: 3px 0; } ul { margin: 2px 0; padding-left: 18px; }</style>

# Project 4 Discussion Questions

## 1. Why is a listening socket separate from the descriptors returned by accept? How can two accepted sockets share a local port without receiving each other's data? How do you record a completed connection that has not been accepted yet?
The listener and an accepted socket do different jobs. The listener only owns a port and collects new connections.
It has no peer, no byte stream and no transport record. An accepted socket is one byte stream to one peer. If
`accept` turned the listener into the connection, the port would stop accepting until something re-listened, and a
second client would be blocked. So in our code the listener (fd 1 on node 3) stays in `LISTEN`, and each connection
gets its own descriptor (fd 2, fd 3) with its own transport record.

Two accepted sockets can both use local port 41 because a connection is identified by the whole tuple
(local node, local port, remote node, remote port), not by the port. `TransportP.findExact` matches every incoming
segment on all three of local port, source node and source port, so 3:41<-1:10 and 3:41<-4:10 (scenario C, same source
port 10 on two nodes) reach different records. Only a SYN that matches no record is offered to the listener.

A completed connection that is not accepted yet is a descriptor entry in state `READY_TO_ACCEPT` (table scanning). The
entry is reserved when the SYN is admitted (`HANDSHAKING`, owner = listener fd). The `SYN_RCVD -> ESTABLISHED`
transition marks it `READY_TO_ACCEPT` and gives it a completion number. `accept` returns the oldest one and marks it
`CONNECTED`, so each connection is returned once. In the API test, two connections waited this way while accepts were
paused, one already holding 55 unread bytes.

## 2. Why can a 256-byte message need several writes, packets and reads? How does your application advance after a partial write and recognize a message spanning several reads?
Every layer is smaller than the message. A packet is 28 bytes, and only 11 of them are data after the IP and transport
headers, so 256 bytes need at least 24 data segments each way. The transport send and receive buffers are 128 bytes,
so `write` can only accept what fits: our first writes of 31 were accepted in full until 124 bytes were queued, then
`accepted=4`, then pieces of 9-11 as ACKs freed space. The window lets only 44 bytes be in flight. Reads return what has
arrived in order, so a 7-byte read can return 7, then 4.

The client keeps a `sendOff` per connection. Each pass it builds up to 31 bytes starting at `sendOff` from the
message generator, calls `write`, and adds only the returned count. If 4 of 31 are accepted, the next attempt starts 4
bytes later, so the 27-byte suffix is sent next with no gaps and no repeats. A would-block leaves `sendOff` unchanged.
For the echo, the client keeps `echoOff` and checks each received byte against the generator at that offset. The
message is complete when `echoOff` reaches 256 (the newline is the last byte), no matter how the bytes were split
across reads. The server tracks newlines per socket, so a boundary can fall anywhere in a read.

## 3. How does your interface distinguish would-block, EOF and a failed connection? What would go wrong if an empty receive buffer were always treated as EOF?
They are different negative results. `read` returns `SOCK_EWOULDBLOCK` (-1) when the connection is open and nothing has
arrived, `SOCK_EOF` (-2) only when the peer's FIN has been received in order (`finRcvd`) and every byte before it has been
read, and `SOCK_ECONNFAIL` (-7) once the transport gave up after 8 retransmissions (or `connectDone` / `connFailed`
reported it). A zero-length read returns 0, which is never EOF. Each client checks this right after connecting:
`read(len 0)=0`, `read(empty)=WOULD_BLOCK`.

If an empty buffer meant EOF, the first read after `connect`, or any read in the gap between two packets, would look like
the end of the stream. The client would stop checking and close with most of its echo missing, and the server would close
right after accept, before the client's bytes arrived. Data still in flight, or bytes the peer sends after a pause, would
be lost, and a slow or briefly paused connection would be reported as finished.

## 4. How is a slow consumer or a closing connection isolated from another connection on the same node? Name one design choice that simplified your implementation.
Every connection has its own transport record (buffers, window, timers), its own descriptor and its own app state
(offsets, echo buffer, pause flag). Nothing is shared except the timer, and the timer gives each socket a bounded turn
in round-robin order. A would-block only ends that socket's turn. In the pause test, reads on 3:41<-1:10 stopped. Its
receive buffer filled to 128 bytes, its window went to 0 and node 1 sent zero-window probes, but the transport kept
ACKing and 3:41<-4:10 finished its whole 256-byte exchange in the meantime. After resume, the paused one finished too.
Closing is just as local: `close` only touches its own record. In the close-isolation test, I2 closed while I1 stayed
open and exchanged a second message, the listener kept running, and a new connection reused the freed fd 2 (generation 2).

The choice that simplified the most: **the descriptor table holds only references and the acceptance state, never stream
data.** Bytes, sequence numbers and windows live only in the Project 3 record, so there was nothing to keep in sync.
`HANDSHAKING / READY_TO_ACCEPT / CONNECTED` live in the same small table, so `accept` is a scan with no separate queue.
Moving the listener out of transport also freed a whole 256-byte record per server.
