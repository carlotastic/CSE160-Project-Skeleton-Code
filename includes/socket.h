#ifndef __SOCKET_H__
#define __SOCKET_H__

// Project 4: stream-socket layer.
// A socket descriptor is a small LOCAL handle (an index + 1 into this node's
// descriptor table). It never goes on the wire. The bytes, sequence numbers,
// windows and timers live in exactly one place: the Project 3 transport
// record (tcpConn in tcp.h) that the descriptor points to with `conn`.

enum{
    MAX_NUM_OF_SOCKETS = 10,   // descriptor table entries per node (fd 1..10)
    SOCK_MAX_BACKLOG = 4,      // most connections one listener may hold un-accepted
    NULL_SOCKET = 0,           // "no descriptor"
    ROOT_SOCKET_ADDR = 255,
    ROOT_SOCKET_PORT = 255,    // reserved, bind() refuses it
    SOCK_MIN_PORT = 1,         // valid course ports are 1..254
    SOCK_MAX_PORT = 254,
    SOCK_MAX_NODE = 254,       // valid node addresses are 1..254 (DV uses 8-bit ids)
    SOCK_MAX_IO = 32767,       // largest count a signed 16-bit result can report
    SOCKET_BUFFER_SIZE = 128,  // = TCP_BUFFER_SIZE, the transport's per-direction buffer
};

// ---------------------------------------------------------------------------
// Result convention (one convention for every call):
//   > 0  : read/write -> bytes transferred; socket/accept -> the new descriptor
//   = 0  : SOCK_OK for bind/listen/connect/close/release; for read/write a
//          ZERO-LENGTH request (never EOF)
//   < 0  : one of the codes below
// ---------------------------------------------------------------------------
typedef int16_t sock_res_t;

enum{
    SOCK_INPROGRESS  =  1,  // close(): graceful close started; closeDone() follows
    SOCK_OK          =  0,
    SOCK_EWOULDBLOCK = -1,  // temporary: nothing to read / no send space / nothing to accept / still connecting
    SOCK_EOF         = -2,  // read(): peer closed its direction AND every byte before it was consumed
    SOCK_EBADF       = -3,  // invalid descriptor (out of range, free, or not yet handed to the app)
    SOCK_EINVAL      = -4,  // invalid state for this call, or invalid argument / address / port
    SOCK_EADDRINUSE  = -5,  // bind(): this local port is already owned by another socket
    SOCK_ENORES      = -6,  // no resources: descriptor table or transport records exhausted
    SOCK_ECONNFAIL   = -7   // the connection failed (no answer after the transport retry limit)
};

// Socket (descriptor) states. Kept separate from the transport states in tcp.h.
// SK_HANDSHAKING / SK_READY / SK_CONNECTED are the acceptance bookkeeping
// (HANDSHAKING / READY_TO_ACCEPT / ACCEPTED) for connections that arrive at a listener.
enum{
    SK_FREE = 0,      // unused entry
    SK_ALLOCATED,     // socket() done, not bound
    SK_BOUND,         // bind() done
    SK_LISTEN,        // listen() done: accepts connections for its local port
    SK_CONNECTING,    // client: connect() started, SYN sent, waiting for connectDone
    SK_HANDSHAKING,   // server: SYN received, handshake in progress (reserved, not visible to the app)
    SK_READY,         // server: handshake complete, waiting for accept() (READY_TO_ACCEPT)
    SK_CONNECTED,     // a connected byte stream owned by the app (client connected, or ACCEPTED)
    SK_CLOSING,       // app called close(): graceful close in progress, reads still allowed
    SK_FAILED         // the connection failed; the app must close() the descriptor
};

typedef nx_uint8_t nx_socket_port_t;
typedef uint8_t socket_port_t;

// socket_addr_t is a simplified version of an IP connection endpoint.
typedef nx_struct socket_addr_t{
    nx_socket_port_t port;
    nx_uint16_t addr;
}socket_addr_t;

// File descriptor id. Each id is associated with a socket_store_t
typedef uint8_t socket_t;

// One descriptor-table entry. It holds identity and acceptance bookkeeping only;
// no stream buffers (those are the transport record's).
typedef struct socket_store_t{
    uint8_t  state;          // SK_*
    uint8_t  gen;            // bumped every time this entry is allocated (stale-handle guard)
    uint16_t localAddr;
    socket_port_t localPort;
    uint16_t remoteAddr;
    socket_port_t remotePort;
    int8_t   conn;           // transport record index (TransportP conns[]), -1 = none
    socket_t listener;       // SK_HANDSHAKING / SK_READY: the listening fd that owns it
    uint8_t  backlog;        // SK_LISTEN: max un-accepted connections (handshaking + ready)
    uint16_t readyOrder;     // SK_READY: handshake-completion order; accept() takes the oldest
    bool     eofSeen;        // read() has reported EOF once (log it only once)
}socket_store_t;

#endif
