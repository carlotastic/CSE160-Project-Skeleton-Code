#include "../../includes/tcp.h"

// Project 3 reliable transport, as seen by the Project 4 socket layer (SocketP).
// `id` is a transport connection record index (0..MAX_CONNECTIONS-1).
// Applications never use this interface directly: they use Transport (sockets).
interface TCP{

    // client: opens a connection, returns the record id (-1 if no record is free or the tuple exists)
    command int8_t connect(uint8_t srcPort, uint16_t destAddr, uint8_t destPort);

    // queue bytes to send, returns how many were copied into the send buffer (may be fewer than len)
    command uint16_t write(uint8_t id, uint8_t* buf, uint16_t len);

    // take received in-order bytes out of the buffer, returns how many were read (frees window space)
    command uint16_t read(uint8_t id, uint8_t* buf, uint16_t len);

    // graceful close: send the remaining data, then FIN
    command error_t close(uint8_t id);

    // drop the record immediately, no FIN (used for listener shutdown and release())
    command void abort(uint8_t id);

    // TRUE once the peer's FIN arrived in order (EOF after the buffered bytes are read)
    command bool peerClosed(uint8_t id);

    // status for the socket table dump
    command uint8_t getState(uint8_t id);
    command uint8_t rcvQueued(uint8_t id);   // received, not yet read by the app
    command uint8_t sndQueued(uint8_t id);   // written by the app, not yet ACKed
    command char* stateName(uint8_t state);

    // find a connection by its 4 values (our port, their node address, their port)
    command int8_t findConn(uint8_t localPort, uint16_t remoteAddr, uint8_t remotePort);

    // server: a SYN for localPort arrived from remoteAddr:remotePort and record `id` is free.
    // Return TRUE to start the handshake on that record, FALSE to ignore the SYN
    // (no listener, backlog full or no descriptor: the client retries, Project 3 behavior).
    event bool incoming(uint8_t id, uint8_t localPort, uint16_t remoteAddr, uint8_t remotePort);

    event void connectDone(uint8_t id, error_t result); // client: handshake finished or failed
    event void established(uint8_t id);                 // server: handshake finished (not yet accepted)
    event void closed(uint8_t id, error_t result);      // record released: SUCCESS = graceful, FAIL = gave up
}
