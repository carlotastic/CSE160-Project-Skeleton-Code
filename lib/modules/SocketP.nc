#include "../../includes/socket.h"
#include "../../includes/tcp.h"
#include "../../includes/channels.h"

// Project 4 socket layer: descriptors on top of the Project 3 transport.
//
// - A descriptor (fd 1..MAX_NUM_OF_SOCKETS) is an index+1 into socks[].
// - A connected descriptor points at ONE transport record (conn). The bytes,
//   sequence numbers, windows and timers stay in that record; nothing is copied here.
// - Listeners exist only here (no transport record, no stream buffers).
// - Acceptance bookkeeping is in this table (design choice B, table scanning):
//   SK_HANDSHAKING -> SK_READY (READY_TO_ACCEPT) -> SK_CONNECTED (ACCEPTED).
//   The descriptor is reserved when the SYN is admitted, so a completed
//   handshake always has a descriptor waiting and accept() can never run out.
module SocketP{
   provides interface Transport;
   uses interface TCP;
}

implementation{
   socket_store_t socks[MAX_NUM_OF_SOCKETS];
   uint16_t readyCounter = 0; // orders completed handshakes (accept is FIFO)

   char* skName(uint8_t s){
      switch(s){
         case SK_FREE:        return "FREE";
         case SK_ALLOCATED:   return "ALLOCATED";
         case SK_BOUND:       return "BOUND";
         case SK_LISTEN:      return "LISTEN";
         case SK_CONNECTING:  return "CONNECTING";
         case SK_HANDSHAKING: return "HANDSHAKING";
         case SK_READY:       return "READY_TO_ACCEPT";
         case SK_CONNECTED:   return "CONNECTED";
         case SK_CLOSING:     return "CLOSING";
         case SK_FAILED:      return "FAILED";
         default:             return "?";
      }
   }

   char* resName(sock_res_t r){
      switch(r){
         case SOCK_INPROGRESS:  return "INPROGRESS";
         case SOCK_OK:          return "OK";
         case SOCK_EWOULDBLOCK: return "WOULD_BLOCK";
         case SOCK_EOF:         return "EOF";
         case SOCK_EBADF:       return "EBADF";
         case SOCK_EINVAL:      return "EINVAL";
         case SOCK_EADDRINUSE:  return "EADDRINUSE";
         case SOCK_ENORES:      return "ENORES";
         case SOCK_ECONNFAIL:   return "ECONNFAIL";
         default:               return (r > 0) ? "COUNT" : "?";
      }
   }

   bool fdInRange(socket_t fd){
      return fd >= 1 && fd <= MAX_NUM_OF_SOCKETS;
   }

   socket_store_t* sk(socket_t fd){
      return &socks[fd - 1];
   }

   bool validPort(uint8_t p){
      return p >= SOCK_MIN_PORT && p <= SOCK_MAX_PORT;
   }

   bool validNode(uint16_t a){
      return a >= 1 && a <= SOCK_MAX_NODE;
   }

   // the descriptor must be in range, allocated, and already handed to the app
   // (HANDSHAKING / READY entries are reserved for accept() and are not usable yet)
   sock_res_t checkFd(socket_t fd, char* op){
      uint8_t st;

      if(!fdInRange(fd)){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu %s -> EBADF (descriptor outside 1..%d)\n",
             TOS_NODE_ID, fd, op, MAX_NUM_OF_SOCKETS);
         return SOCK_EBADF;
      }
      st = sk(fd)->state;
      if(st == SK_FREE || st == SK_HANDSHAKING || st == SK_READY){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu %s -> EBADF (descriptor is %s)\n",
             TOS_NODE_ID, fd, op, skName(st));
         return SOCK_EBADF;
      }
      return SOCK_OK;
   }

   // claim a free entry; the generation changes so an old handle can be detected
   socket_t allocSlot(){
      uint8_t i;
      uint8_t g;

      for(i = 0; i < MAX_NUM_OF_SOCKETS; i++){
         if(socks[i].state == SK_FREE){
            g = socks[i].gen;
            memset(&socks[i], 0, sizeof(socket_store_t));
            socks[i].gen   = g + 1;
            socks[i].state = SK_ALLOCATED;
            socks[i].conn  = -1;
            return i + 1;
         }
      }
      return NULL_SOCKET;
   }

   void freeSlot(socket_t fd){
      sk(fd)->state = SK_FREE;
      sk(fd)->conn  = -1;
   }

   // is a local port owned by any socket (listener, bound, connected or accepted)?
   bool portInUse(uint8_t port){
      uint8_t i;
      for(i = 0; i < MAX_NUM_OF_SOCKETS; i++){
         if(socks[i].state != SK_FREE && socks[i].state != SK_ALLOCATED
            && socks[i].localPort == port){
            return TRUE;
         }
      }
      return FALSE;
   }

   // the descriptor that owns a transport record (each record has at most one)
   socket_t fdForConn(uint8_t conn){
      uint8_t i;
      for(i = 0; i < MAX_NUM_OF_SOCKETS; i++){
         if(socks[i].state != SK_FREE && socks[i].conn == (int8_t) conn){
            return i + 1;
         }
      }
      return NULL_SOCKET;
   }

   socket_t listenerForPort(uint8_t port){
      uint8_t i;
      for(i = 0; i < MAX_NUM_OF_SOCKETS; i++){
         if(socks[i].state == SK_LISTEN && socks[i].localPort == port){
            return i + 1;
         }
      }
      return NULL_SOCKET;
   }

   // connections a listener holds that the app has not accepted yet
   uint8_t pendingFor(socket_t lfd){
      uint8_t i;
      uint8_t n = 0;
      for(i = 0; i < MAX_NUM_OF_SOCKETS; i++){
         if((socks[i].state == SK_HANDSHAKING || socks[i].state == SK_READY)
            && socks[i].listener == lfd){
            n++;
         }
      }
      return n;
   }

   // listener close: its un-accepted connections can never be accepted now, drop them.
   // Accepted (SK_CONNECTED) sockets are independent and are NOT touched.
   void dropPending(socket_t lfd){
      uint8_t i;
      for(i = 0; i < MAX_NUM_OF_SOCKETS; i++){
         if((socks[i].state == SK_HANDSHAKING || socks[i].state == SK_READY)
            && socks[i].listener == lfd){
            dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<->%hu:%hhu] dropped (%s, never accepted): its listener closed\n",
                TOS_NODE_ID, i + 1, socks[i].localAddr, socks[i].localPort,
                socks[i].remoteAddr, socks[i].remotePort, skName(socks[i].state));
            if(socks[i].conn >= 0){
               call TCP.abort(socks[i].conn);
            }
            freeSlot(i + 1);
         }
      }
   }

   // ======================= socket calls =======================

   command sock_res_t Transport.socket(){
      socket_t fd;

      fd = allocSlot();
      if(fd == NULL_SOCKET){
         dbg(SOCKET_CHANNEL, "node=%hu SOCKET -> ENORES (descriptor table full, %d entries)\n",
             TOS_NODE_ID, MAX_NUM_OF_SOCKETS);
         return SOCK_ENORES;
      }
      dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu SOCKET allocated (gen %hhu)\n", TOS_NODE_ID, fd, sk(fd)->gen);
      return fd;
   }

   command sock_res_t Transport.bind(socket_t fd, socket_addr_t* addr){
      sock_res_t r;
      socket_store_t* s;

      r = checkFd(fd, "BIND");
      if(r != SOCK_OK){
         return r;
      }
      s = sk(fd);
      if(s->state != SK_ALLOCATED){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu BIND -> EINVAL (socket is %s, only a new socket can be bound)\n",
             TOS_NODE_ID, fd, skName(s->state));
         return SOCK_EINVAL;
      }
      if(addr == NULL || addr->addr != TOS_NODE_ID || !validPort(addr->port)){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu BIND %hu:%hhu -> EINVAL (must be this node's address and a port %d..%d)\n",
             TOS_NODE_ID, fd, (addr == NULL) ? 0 : (uint16_t) addr->addr,
             (addr == NULL) ? 0 : (uint8_t) addr->port, SOCK_MIN_PORT, SOCK_MAX_PORT);
         return SOCK_EINVAL;
      }
      if(portInUse(addr->port)){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu BIND %hu:%hhu -> EADDRINUSE (port already owned)\n",
             TOS_NODE_ID, fd, TOS_NODE_ID, (uint8_t) addr->port);
         return SOCK_EADDRINUSE;
      }
      s->localAddr = TOS_NODE_ID;
      s->localPort = addr->port;
      s->state     = SK_BOUND;
      dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu BIND local=%hu:%hhu\n", TOS_NODE_ID, fd, s->localAddr, s->localPort);
      return SOCK_OK;
   }

   command sock_res_t Transport.listen(socket_t fd, uint8_t backlog){
      sock_res_t r;
      socket_store_t* s;

      r = checkFd(fd, "LISTEN");
      if(r != SOCK_OK){
         return r;
      }
      s = sk(fd);
      if(s->state != SK_BOUND){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu LISTEN -> EINVAL (socket is %s, must be BOUND)\n",
             TOS_NODE_ID, fd, skName(s->state));
         return SOCK_EINVAL;
      }
      if(backlog == 0){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu LISTEN -> EINVAL (backlog 0)\n", TOS_NODE_ID, fd);
         return SOCK_EINVAL;
      }
      if(backlog > SOCK_MAX_BACKLOG){
         backlog = SOCK_MAX_BACKLOG;
      }
      s->backlog = backlog;
      s->state   = SK_LISTEN;
      dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu LISTEN local=%hu:%hhu backlog=%hhu\n",
          TOS_NODE_ID, fd, s->localAddr, s->localPort, backlog);
      return SOCK_OK;
   }

   // a local operation: hand the app one completed connection, oldest first
   command sock_res_t Transport.accept(socket_t fd){
      sock_res_t r;
      uint8_t i;
      socket_t best = NULL_SOCKET;
      socket_store_t* s;

      r = checkFd(fd, "ACCEPT");
      if(r != SOCK_OK){
         return r;
      }
      if(sk(fd)->state != SK_LISTEN){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu ACCEPT -> EINVAL (socket is %s, not a listener)\n",
             TOS_NODE_ID, fd, skName(sk(fd)->state));
         return SOCK_EINVAL;
      }

      // table scan: the READY entry of THIS listener with the oldest completion
      for(i = 0; i < MAX_NUM_OF_SOCKETS; i++){
         if(socks[i].state == SK_READY && socks[i].listener == fd){
            if(best == NULL_SOCKET || socks[i].readyOrder < sk(best)->readyOrder){
               best = i + 1;
            }
         }
      }
      if(best == NULL_SOCKET){
         return SOCK_EWOULDBLOCK; // nothing ready now; never wait here
      }

      s = sk(best);
      s->state = SK_CONNECTED; // READY_TO_ACCEPT -> ACCEPTED: returned exactly once
      dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu ACCEPT local=%hu:%hhu remote=%hu:%hhu (listener fd=%hhu, conn record %hhd, %hhu still pending)\n",
          TOS_NODE_ID, best, s->localAddr, s->localPort, s->remoteAddr, s->remotePort,
          fd, s->conn, pendingFor(fd));
      return best;
   }

   command sock_res_t Transport.connect(socket_t fd, socket_addr_t* addr){
      sock_res_t r;
      socket_store_t* s;
      int8_t conn;

      r = checkFd(fd, "CONNECT");
      if(r != SOCK_OK){
         return r;
      }
      s = sk(fd);
      if(s->state != SK_BOUND){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu CONNECT -> EINVAL (socket is %s, must be BOUND)\n",
             TOS_NODE_ID, fd, skName(s->state));
         return SOCK_EINVAL;
      }
      if(addr == NULL || !validNode(addr->addr) || addr->addr == TOS_NODE_ID || !validPort(addr->port)){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu CONNECT %hu:%hhu -> EINVAL (bad remote address or port)\n",
             TOS_NODE_ID, fd, (addr == NULL) ? 0 : (uint16_t) addr->addr,
             (addr == NULL) ? 0 : (uint8_t) addr->port);
         return SOCK_EINVAL;
      }

      conn = call TCP.connect(s->localPort, addr->addr, addr->port);
      if(conn < 0){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu CONNECT -> ENORES (no free transport record, %d per node)\n",
             TOS_NODE_ID, fd, MAX_CONNECTIONS);
         return SOCK_ENORES;
      }
      s->conn       = conn;
      s->remoteAddr = addr->addr;
      s->remotePort = addr->port;
      s->state      = SK_CONNECTING;
      dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu CONNECT local=%hu:%hhu remote=%hu:%hhu started (conn record %hhd)\n",
          TOS_NODE_ID, fd, s->localAddr, s->localPort, s->remoteAddr, s->remotePort, conn);
      return SOCK_OK;
   }

   command sock_res_t Transport.write(socket_t fd, uint8_t* buff, uint16_t bufflen){
      sock_res_t r;
      socket_store_t* s;
      uint16_t n;

      r = checkFd(fd, "WRITE");
      if(r != SOCK_OK){
         return r;
      }
      s = sk(fd);
      switch(s->state){
         case SK_CONNECTED:  break;
         case SK_CONNECTING: return SOCK_EWOULDBLOCK; // not established yet
         case SK_FAILED:     return SOCK_ECONNFAIL;
         case SK_CLOSING:    return SOCK_EINVAL;      // no new writes after close starts
         default:            return SOCK_EINVAL;      // listener / unconnected socket
      }
      if(bufflen == 0){
         return 0;               // zero-length write: zero, nothing else implied
      }
      if(buff == NULL || s->conn < 0){
         return SOCK_EINVAL;
      }
      if(bufflen > SOCK_MAX_IO){
         bufflen = SOCK_MAX_IO;  // the count must fit the signed result
      }
      // the transport copies the accepted prefix into its own send buffer,
      // so the caller may reuse buff as soon as we return
      n = call TCP.write(s->conn, buff, bufflen);
      if(n == 0){
         return SOCK_EWOULDBLOCK; // send buffer full: retry later
      }
      return n;
   }

   command sock_res_t Transport.read(socket_t fd, uint8_t* buff, uint16_t bufflen){
      sock_res_t r;
      socket_store_t* s;
      uint16_t n;

      r = checkFd(fd, "READ");
      if(r != SOCK_OK){
         return r;
      }
      s = sk(fd);
      switch(s->state){
         case SK_CONNECTED:
         case SK_CLOSING:    break;                   // unread data stays readable while closing
         case SK_CONNECTING: return SOCK_EWOULDBLOCK;
         case SK_FAILED:     return SOCK_ECONNFAIL;
         default:            return SOCK_EINVAL;
      }
      if(bufflen == 0){
         return 0;               // zero-length read: zero, NOT EOF
      }
      if(buff == NULL || s->conn < 0){
         return SOCK_EINVAL;
      }
      if(bufflen > SOCK_MAX_IO){
         bufflen = SOCK_MAX_IO;
      }
      // consuming bytes here is what frees receive window space (Project 3 flow control)
      n = call TCP.read(s->conn, buff, bufflen);
      if(n > 0){
         return n;
      }
      // empty buffer: EOF only if the peer's FIN arrived (every earlier byte is consumed)
      if(call TCP.peerClosed(s->conn)){
         if(!s->eofSeen){
            s->eofSeen = TRUE;
            dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<->%hu:%hhu] EOF (peer closed, all bytes consumed)\n",
                TOS_NODE_ID, fd, s->localAddr, s->localPort, s->remoteAddr, s->remotePort);
         }
         return SOCK_EOF;
      }
      return SOCK_EWOULDBLOCK;  // open connection, nothing yet
   }

   command sock_res_t Transport.close(socket_t fd){
      sock_res_t r;
      socket_store_t* s;

      r = checkFd(fd, "CLOSE");
      if(r != SOCK_OK){
         return r;
      }
      s = sk(fd);
      switch(s->state){
         case SK_LISTEN:
            // stop accepting; accepted sockets are separate entries and stay open
            dropPending(fd);
            dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu CLOSE listener local=%hu:%hhu, descriptor freed (accepted sockets unaffected)\n",
                TOS_NODE_ID, fd, s->localAddr, s->localPort);
            freeSlot(fd);
            return SOCK_OK;

         case SK_CONNECTED:
            if(call TCP.close(s->conn) != SUCCESS){
               dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu CLOSE -> EINVAL (transport in %s cannot close)\n",
                   TOS_NODE_ID, fd, call TCP.stateName(call TCP.getState(s->conn)));
               return SOCK_EINVAL;
            }
            s->state = SK_CLOSING;
            dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<->%hu:%hhu] CLOSE started: queued bytes first, then FIN; fd valid until closeDone\n",
                TOS_NODE_ID, fd, s->localAddr, s->localPort, s->remoteAddr, s->remotePort);
            return SOCK_INPROGRESS;

         case SK_CLOSING:
            return SOCK_INPROGRESS; // already closing

         case SK_CONNECTING:
            // no connection to shut down gracefully yet: drop the attempt
            call TCP.abort(s->conn);
            dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu CLOSE while connecting: attempt dropped, descriptor freed\n",
                TOS_NODE_ID, fd);
            freeSlot(fd);
            return SOCK_OK;

         default: // ALLOCATED, BOUND, FAILED: no transport record
            dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu CLOSE (%s), descriptor freed\n", TOS_NODE_ID, fd, skName(s->state));
            freeSlot(fd);
            return SOCK_OK;
      }
   }

   command sock_res_t Transport.release(socket_t fd){
      sock_res_t r;
      socket_store_t* s;

      r = checkFd(fd, "RELEASE");
      if(r != SOCK_OK){
         return r;
      }
      s = sk(fd);
      if(s->state == SK_LISTEN){
         dropPending(fd);
      } else if(s->conn >= 0){
         call TCP.abort(s->conn); // unread data and unsent bytes are abandoned
      }
      dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu RELEASE (hard close from %s), descriptor freed\n",
          TOS_NODE_ID, fd, skName(s->state));
      freeSlot(fd);
      return SOCK_OK;
   }

   command uint8_t Transport.state(socket_t fd){
      if(!fdInRange(fd)){
         return SK_FREE;
      }
      return sk(fd)->state;
   }

   command uint8_t Transport.generation(socket_t fd){
      if(!fdInRange(fd)){
         return 0;
      }
      return sk(fd)->gen;
   }

   command char* Transport.resultName(sock_res_t r){
      return resName(r);
   }

   command sock_res_t Transport.getAddrs(socket_t fd, socket_addr_t* local, socket_addr_t* remote){
      socket_store_t* s;

      if(!fdInRange(fd) || sk(fd)->state == SK_FREE){
         return SOCK_EBADF;
      }
      s = sk(fd);
      if(local != NULL){
         local->addr = s->localAddr;
         local->port = s->localPort;
      }
      if(remote != NULL){
         remote->addr = s->remoteAddr;
         remote->port = s->remotePort;
      }
      return SOCK_OK;
   }

   command void Transport.dump(){
      uint8_t i;
      uint8_t used = 0;
      socket_store_t* s;

      for(i = 0; i < MAX_NUM_OF_SOCKETS; i++){
         if(socks[i].state != SK_FREE){
            used++;
         }
      }
      dbg(SOCKET_CHANNEL, "node=%hu SOCKET TABLE: %hhu/%d descriptors used, %d transport records, max backlog %d\n",
          TOS_NODE_ID, used, MAX_NUM_OF_SOCKETS, MAX_CONNECTIONS, SOCK_MAX_BACKLOG);
      for(i = 0; i < MAX_NUM_OF_SOCKETS; i++){
         s = &socks[i];
         if(s->state == SK_FREE){
            continue;
         }
         if(s->state == SK_LISTEN){
            dbg(SOCKET_CHANNEL, "node=%hu   fd=%hhu gen=%hhu %s local=%hu:%hhu backlog=%hhu pending=%hhu\n",
                TOS_NODE_ID, i + 1, s->gen, skName(s->state), s->localAddr, s->localPort,
                s->backlog, pendingFor(i + 1));
         } else if(s->conn >= 0){
            dbg(SOCKET_CHANNEL, "node=%hu   fd=%hhu gen=%hhu %s local=%hu:%hhu remote=%hu:%hhu conn=%hhd tcp=%s unread=%hhu unacked=%hhu\n",
                TOS_NODE_ID, i + 1, s->gen, skName(s->state), s->localAddr, s->localPort,
                s->remoteAddr, s->remotePort, s->conn,
                call TCP.stateName(call TCP.getState(s->conn)),
                call TCP.rcvQueued(s->conn), call TCP.sndQueued(s->conn));
         } else{
            dbg(SOCKET_CHANNEL, "node=%hu   fd=%hhu gen=%hhu %s local=%hu:%hhu\n",
                TOS_NODE_ID, i + 1, s->gen, skName(s->state), s->localAddr, s->localPort);
         }
      }
   }

   // ======================= transport events =======================

   // a SYN without a record: admit it only if a listener has room, and reserve
   // the descriptor now so the finished connection can always be accepted
   event bool TCP.incoming(uint8_t id, uint8_t localPort, uint16_t remoteAddr, uint8_t remotePort){
      socket_t lfd;
      socket_t fd;
      uint8_t pending;
      socket_store_t* s;

      lfd = listenerForPort(localPort);
      if(lfd == NULL_SOCKET){
         dbg(SOCKET_CHANNEL, "node=%hu SYN from %hu:%hhu for port %hhu: no listener, ignored\n",
             TOS_NODE_ID, remoteAddr, remotePort, localPort);
         return FALSE;
      }
      pending = pendingFor(lfd);
      if(pending >= sk(lfd)->backlog){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu SYN from %hu:%hhu: backlog full (%hhu/%hhu waiting), ignored (client retries)\n",
             TOS_NODE_ID, lfd, remoteAddr, remotePort, pending, sk(lfd)->backlog);
         return FALSE;
      }
      fd = allocSlot();
      if(fd == NULL_SOCKET){
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu SYN from %hu:%hhu: descriptor table full, ignored (client retries)\n",
             TOS_NODE_ID, lfd, remoteAddr, remotePort);
         return FALSE;
      }
      s = sk(fd);
      s->state      = SK_HANDSHAKING;
      s->localAddr  = TOS_NODE_ID;
      s->localPort  = localPort;     // inherits the listener's port (no bind)
      s->remoteAddr = remoteAddr;
      s->remotePort = remotePort;
      s->conn       = id;
      s->listener   = lfd;
      dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<->%hu:%hhu] HANDSHAKING (reserved for listener fd=%hhu, conn record %hhu, %hhu/%hhu pending)\n",
          TOS_NODE_ID, fd, s->localAddr, s->localPort, remoteAddr, remotePort,
          lfd, id, pending + 1, sk(lfd)->backlog);
      return TRUE;
   }

   // server handshake complete: remember it until the app calls accept()
   event void TCP.established(uint8_t id){
      socket_t fd;
      socket_store_t* s;

      fd = fdForConn(id);
      if(fd == NULL_SOCKET || sk(fd)->state != SK_HANDSHAKING){
         return; // only HANDSHAKING -> READY; never re-queue a connection
      }
      s = sk(fd);
      s->state      = SK_READY;
      s->readyOrder = ++readyCounter;
      dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<->%hu:%hhu] READY_TO_ACCEPT (transport ESTABLISHED, waiting for accept on fd=%hhu)\n",
          TOS_NODE_ID, fd, s->localAddr, s->localPort, s->remoteAddr, s->remotePort, s->listener);
      signal Transport.acceptReady(s->listener);
   }

   event void TCP.connectDone(uint8_t id, error_t result){
      socket_t fd;
      socket_store_t* s;

      fd = fdForConn(id);
      if(fd == NULL_SOCKET || sk(fd)->state != SK_CONNECTING){
         return;
      }
      s = sk(fd);
      if(result == SUCCESS){
         s->state = SK_CONNECTED;
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<->%hu:%hhu] CONNECTED\n",
             TOS_NODE_ID, fd, s->localAddr, s->localPort, s->remoteAddr, s->remotePort);
         signal Transport.connectDone(fd, SOCK_OK);
      } else{
         s->state = SK_FAILED;
         s->conn  = -1; // the transport already released its record
         dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<->%hu:%hhu] CONNECT FAILED -> ECONNFAIL (fd stays until close)\n",
             TOS_NODE_ID, fd, s->localAddr, s->localPort, s->remoteAddr, s->remotePort);
         signal Transport.connectDone(fd, SOCK_ECONNFAIL);
      }
   }

   // the transport released a record: detach it from its descriptor right now,
   // so a reused record can never be reached through an old descriptor
   event void TCP.closed(uint8_t id, error_t result){
      socket_t fd;
      socket_store_t* s;

      fd = fdForConn(id);
      if(fd == NULL_SOCKET){
         return;
      }
      s = sk(fd);
      s->conn = -1;
      switch(s->state){
         case SK_HANDSHAKING:
         case SK_READY:
            dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<->%hu:%hhu] dropped before accept (%s failed), descriptor freed\n",
                TOS_NODE_ID, fd, s->localAddr, s->localPort, s->remoteAddr, s->remotePort, skName(s->state));
            freeSlot(fd);
            break;

         case SK_CLOSING:
            dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<->%hu:%hhu] CLOSED %s, descriptor freed\n",
                TOS_NODE_ID, fd, s->localAddr, s->localPort, s->remoteAddr, s->remotePort,
                (result == SUCCESS) ? "gracefully" : "after failure");
            freeSlot(fd);
            signal Transport.closeDone(fd, (result == SUCCESS) ? SOCK_OK : SOCK_ECONNFAIL);
            break;

         default: // SK_CONNECTED: the connection broke while the app still used it
            s->state = SK_FAILED;
            dbg(SOCKET_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<->%hu:%hhu] CONNECTION FAILED -> ECONNFAIL (fd stays until close)\n",
                TOS_NODE_ID, fd, s->localAddr, s->localPort, s->remoteAddr, s->remotePort);
            signal Transport.connFailed(fd);
            break;
      }
   }
}
