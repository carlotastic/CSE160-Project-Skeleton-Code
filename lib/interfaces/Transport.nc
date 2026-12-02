#include "../../includes/socket.h"

/**
 * Project 4 stream-socket interface (the supplied Transport interface, with
 * signed results so every outcome is distinguishable). Provided by SocketC,
 * which sits on top of the Project 3 transport (TCP interface, TransportC).
 *
 * Result convention for every command (see includes/socket.h):
 *   > 0  bytes transferred (read/write) or a new descriptor (socket/accept)
 *   = 0  SOCK_OK (bind/listen/connect/close/release), or a zero-length read/write
 *   < 0  SOCK_EWOULDBLOCK, SOCK_EOF, SOCK_EBADF, SOCK_EINVAL,
 *        SOCK_EADDRINUSE, SOCK_ENORES, SOCK_ECONNFAIL
 * No command ever waits: anything that cannot finish now returns
 * SOCK_EWOULDBLOCK (retry on a later timer tick) or completes through an event.
 *
 * Packets never pass through this interface: IP delivers transport segments
 * straight to TransportP, so the supplied receive(pack*) is not needed.
 */
interface Transport{
   // Allocate a descriptor (1..MAX_NUM_OF_SOCKETS). SOCK_ENORES if the table is full.
   command sock_res_t socket();

   // Give a new (unbound) socket this node's address and an unused local port.
   // SOCK_EINVAL: not this node / port outside 1..254 / socket not new.
   // SOCK_EADDRINUSE: another socket already owns the port.
   command sock_res_t bind(socket_t fd, socket_addr_t *addr);

   // Bound socket -> listener. backlog = most connections that may be handshaking
   // or waiting for accept at once (1..SOCK_MAX_BACKLOG, larger values are clamped).
   command sock_res_t listen(socket_t fd, uint8_t backlog);

   // Return a NEW connected descriptor for the oldest completed, not-yet-accepted
   // connection of this listener. The listener stays a listener.
   // SOCK_EWOULDBLOCK immediately if none is ready. No packet is sent.
   command sock_res_t accept(socket_t fd);

   // Start the handshake from a bound socket. SOCK_OK means "started", not
   // "connected": connectDone() reports SOCK_OK or SOCK_ECONNFAIL later.
   command sock_res_t connect(socket_t fd, socket_addr_t *addr);

   // Copy a prefix of buff into the transport send buffer; returns its length
   // (may be less than bufflen). The caller may reuse those bytes at once and
   // must retry only the rest. SOCK_EWOULDBLOCK if no space at all.
   command sock_res_t write(socket_t fd, uint8_t *buff, uint16_t bufflen);

   // Copy and consume up to bufflen in-order bytes. SOCK_EWOULDBLOCK if none
   // yet on an open connection; SOCK_EOF only after the peer closed AND every
   // earlier byte was read.
   command sock_res_t read(socket_t fd, uint8_t *buff, uint16_t bufflen);

   // Graceful close. Connected socket: returns SOCK_INPROGRESS, queued bytes
   // are still delivered, then FIN; new writes are refused (SOCK_EINVAL) but
   // reads keep working; the descriptor stays valid until closeDone().
   // Listener / unconnected / failed socket: freed now, returns SOCK_OK.
   // Closing a listener never touches its accepted sockets.
   command sock_res_t close(socket_t fd);

   // Hard close (optional in the spec): free the descriptor now and drop any
   // transport record and unread data, no FIN.
   command sock_res_t release(socket_t fd);

   // ---- status helpers (logging / tests) ----
   command uint8_t state(socket_t fd);        // SK_* (SK_FREE for a bad fd)
   command uint8_t generation(socket_t fd);   // changes every time the entry is reused
   command char* resultName(sock_res_t r);
   command void dump();                       // print the descriptor table
   // like getsockname/getpeername: the endpoints of an allocated socket (either pointer may be NULL)
   command sock_res_t getAddrs(socket_t fd, socket_addr_t *local, socket_addr_t *remote);

   // client: the handshake finished (SOCK_OK) or failed (SOCK_ECONNFAIL; the fd
   // stays in SK_FAILED until the app closes it)
   event void connectDone(socket_t fd, sock_res_t result);

   // a completed connection is waiting on this listener: "try accept()"
   event void acceptReady(socket_t listenFd);

   // an open connection (not being closed) failed; the fd is now SK_FAILED
   event void connFailed(socket_t fd);

   // a close() finished; the descriptor is now FREE and invalid.
   // result = SOCK_OK (graceful) or SOCK_ECONNFAIL (peer stopped answering)
   event void closeDone(socket_t fd, sock_res_t result);
}
