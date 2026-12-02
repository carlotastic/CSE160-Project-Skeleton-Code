/*
 * ANDES Lab - University of California, Merced
 * This class provides the basic functions of a network node.
 *
 * @author UCM ANDES Lab
 * @date   2013/09/03
 *
 * Project 4: the application layer is a text echo service built ONLY on the
 * stream-socket interface (Transport, provided by SocketC). It never calls the
 * transport protocol (TCP) or IP for application data.
 */
#include "includes/packet.h"
#include "includes/socket.h"

//The application layer, and nothing else
module Node{
   uses interface Boot;

   uses interface CommandHandler;

   uses interface Flooding;
   uses interface NeighborDiscovery;
   uses interface DistanceVector;

   uses interface IP;          // ping only
   uses interface Transport;   // sockets: the app's only path to transport

   uses interface Timer<TMilli> as appTimer;
}

implementation{

   enum{
      APP_TICK_MS = 100,         // one service pass over every socket per tick
      APP_BUDGET = 3,            // at most this many read/write attempts per socket per pass
      APP_IO_MAX = 32,           // largest app chunk: write offer, read buffer, echo buffer
      APP_MAX_CLIENTS = 4,
      APP_MAX_SRV = MAX_NUM_OF_SOCKETS,
      DEFAULT_MSG_LEN = 256,
      DEFAULT_WRITE_CHUNK = 31,
      DEFAULT_READ_CHUNK = 7,
      DEFAULT_SRV_READ = 19,
      DEFAULT_BACKLOG = 2,
      MAX_MSG_LEN = 9999,        // the offset field in the message is 4 digits
      CF_HOLD = 0x01             // client flag: keep the connection open after the first echo
   };

   // client phases
   enum{
      CP_FREE = 0,
      CP_CONNECTING,   // connect() started, waiting for connectDone
      CP_WAIT_START,   // established, waiting for cmdStreamStart
      CP_RUNNING,      // sending the message and checking its echo at the same time
      CP_HOLDING,      // message echoed, connection kept open (test option)
      CP_CLOSING       // close() called, reading until EOF, waiting for closeDone
   };

   // per-connection client state (no globals like "current client")
   typedef struct{
      uint8_t  phase;
      socket_t fd;
      uint8_t  gen;            // descriptor generation when we got fd (stale-handle guard)
      uint8_t  localPort;
      uint16_t serverNode;
      uint8_t  serverPort;
      char     tag[2];         // connection tag (used in every log label)
      char     mtag[2];        // tag of the message in flight (drives the generator)
      uint8_t  writeChunk;
      uint8_t  readChunk;
      uint16_t msgLen;         // length of the message in flight (final byte is LF)
      uint8_t  msgNo;          // 1 = first message, 2 = follow-up
      uint16_t sendOff;        // bytes of this message accepted by write()
      uint16_t echoOff;        // bytes of this message's echo read and checked
      uint16_t msgBad;         // wrong bytes in this message's echo
      uint16_t totalSent;
      uint16_t totalEcho;
      uint16_t mismatches;     // wrong or unexpected bytes, all messages
      uint16_t partialWrites;
      uint16_t blockedWrites;
      uint16_t blockedReads;
      bool     hold;
      bool     startReq;
      bool     allOk;          // every message so far echoed exactly
      bool     sawEof;
      bool     wbLogged;       // the current would-block write streak was logged
   } ClientRec;

   // per accepted socket server state
   typedef struct{
      bool     inUse;
      socket_t fd;
      uint8_t  gen;
      uint8_t  localPort;
      uint16_t remoteNode;
      uint8_t  remotePort;
      uint8_t  pend[APP_IO_MAX]; // bytes read but not yet accepted by write (the echo suffix)
      uint8_t  pendLen;
      uint8_t  pendOff;
      uint16_t rxBytes;
      uint16_t echoed;
      uint16_t lineBytes;        // bytes of the current line so far (newline parsing state)
      uint8_t  lines;
      uint16_t partialWrites;
      bool     paused;
      bool     eof;
      bool     closing;
   } ServerConn;

   ClientRec  cli[APP_MAX_CLIENTS];
   ServerConn srv[APP_MAX_SRV];
   socket_t listenFd = NULL_SOCKET;
   uint8_t  listenGen;
   uint8_t  listenPort;
   uint8_t  srvReadChunk = DEFAULT_SRV_READ;
   bool     acceptPaused = FALSE;
   uint8_t  rrClient = 0;   // round-robin starting points
   uint8_t  rrServer = 0;

   // API test counters
   uint8_t tPass;
   uint8_t tTotal;

   // ======================= message construction =======================
   // Byte i of a len-byte message with 2-character tag T0T1 (no other LF):
   //   i == len-1      : '\n'
   //   otherwise p = i%8, base = i-p, the 8-byte cell is  T0 T1 '@' d d d d ' '
   //   where dddd is base in 4 decimal digits. 256 bytes with tag A1 is
   //   "A1@0000 A1@0008 ... A1@0240 A1@0248\n" (32 cells, the last space is LF).
   uint8_t msgByte(char* tag, uint16_t len, uint16_t i){
      uint8_t p;
      uint16_t base;

      if(i + 1 == len){
         return '\n';
      }
      p = i % 8;
      base = i - p;
      switch(p){
         case 0:  return tag[0];
         case 1:  return tag[1];
         case 2:  return '@';
         case 3:  return '0' + (base / 1000) % 10;
         case 4:  return '0' + (base / 100) % 10;
         case 5:  return '0' + (base / 10) % 10;
         case 6:  return '0' + base % 10;
         default: return ' ';
      }
   }

   char tagChar(uint8_t c){
      return (c > 32 && c < 127) ? (char) c : 'X'; // printable, never LF
   }

   uint8_t clampChunk(uint8_t v, uint8_t dflt){
      if(v == 0){ return dflt; }
      if(v > APP_IO_MAX){ return APP_IO_MAX; }
      return v;
   }

   uint16_t clampLen(uint16_t v){
      if(v == 0){ return DEFAULT_MSG_LEN; }
      if(v > MAX_MSG_LEN){ return MAX_MSG_LEN; }
      return v;
   }

   // printable copy of exactly n received bytes (LF shown as \n). Uses the
   // returned length, never a terminating NUL from the stream.
   void toText(uint8_t* data, uint16_t n, char* out){
      uint16_t i;
      uint16_t j = 0;
      for(i = 0; i < n; i++){
         if(data[i] == '\n'){
            out[j++] = '\\';
            out[j++] = 'n';
         } else if(data[i] >= 32 && data[i] < 127){
            out[j++] = data[i];
         } else{
            out[j++] = '.';
         }
      }
      out[j] = '\0';
   }

   // ======================= lookups =======================

   ClientRec* clientByPort(uint8_t port){
      uint8_t i;
      for(i = 0; i < APP_MAX_CLIENTS; i++){
         if(cli[i].phase != CP_FREE && cli[i].localPort == port){
            return &cli[i];
         }
      }
      return NULL;
   }

   // match the descriptor AND its generation, so a reused fd never reaches old state
   ClientRec* clientByFd(socket_t fd){
      uint8_t i;
      for(i = 0; i < APP_MAX_CLIENTS; i++){
         if(cli[i].phase != CP_FREE && cli[i].fd == fd && cli[i].gen == call Transport.generation(fd)){
            return &cli[i];
         }
      }
      return NULL;
   }

   ServerConn* srvByFd(socket_t fd){
      uint8_t i;
      for(i = 0; i < APP_MAX_SRV; i++){
         if(srv[i].inUse && srv[i].fd == fd && srv[i].gen == call Transport.generation(fd)){
            return &srv[i];
         }
      }
      return NULL;
   }

   ServerConn* srvByTuple(uint8_t localPort, uint16_t remoteNode, uint8_t remotePort){
      uint8_t i;
      for(i = 0; i < APP_MAX_SRV; i++){
         if(srv[i].inUse && srv[i].localPort == localPort
            && srv[i].remoteNode == remoteNode && srv[i].remotePort == remotePort){
            return &srv[i];
         }
      }
      return NULL;
   }

   // ======================= client =======================

   void clientSummary(ClientRec* c, sock_res_t closeResult){
      bool ok;

      ok = c->allOk && c->mismatches == 0 && c->sawEof && closeResult == SOCK_OK
           && c->echoOff == c->msgLen;
      dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] SUMMARY sent=%hu echoed=%hu messages=%hhu mismatches=%hu partialWrites=%hu blockedWrites=%hu EOF=%s close=%s -> %s\n",
          TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
          c->totalSent, c->totalEcho, c->msgNo, c->mismatches, c->partialWrites, c->blockedWrites,
          c->sawEof ? "yes" : "no", call Transport.resultName(closeResult),
          ok ? "SUCCESS" : "FAILURE");
   }

   void startClose(ClientRec* c){
      sock_res_t r;
      sock_res_t w;
      uint8_t probe[1];

      probe[0] = 'x';
      r = call Transport.close(c->fd);
      // deliberate check: a write after close() started must be refused
      w = call Transport.write(c->fd, probe, 1);
      dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] CLOSE -> %s; write after close -> %s (refused)\n",
          TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
          call Transport.resultName(r), call Transport.resultName(w));
      c->phase = CP_CLOSING;
   }

   // the whole current message came back
   void messageDone(ClientRec* c){
      if(c->msgBad == 0){
         dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] ECHO_OK bytes=%hu (message %hhu: content, order and count verified)\n",
             TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
             c->msgLen, c->msgNo);
      } else{
         c->allOk = FALSE;
         dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] ECHO_BAD bytes=%hu wrong=%hu (message %hhu)\n",
             TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
             c->msgLen, c->msgBad, c->msgNo);
      }
      if(c->hold){
         c->phase = CP_HOLDING;
         dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] HOLD: connection kept open (test option), waiting for cmdStreamSend/cmdStreamClose\n",
             TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort);
      } else{
         startClose(c);   // only after the complete echo was read and checked
      }
   }

   // compare received echo bytes with the generator, offset by offset
   void checkEcho(ClientRec* c, uint8_t* buf, uint16_t n){
      uint16_t i;

      for(i = 0; i < n; i++){
         if(c->phase == CP_RUNNING && c->echoOff < c->msgLen){
            if(buf[i] != msgByte(c->mtag, c->msgLen, c->echoOff)){
               if(c->msgBad == 0){
                  dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c] MISMATCH at offset %hu: got 0x%02hhx expected 0x%02hhx\n",
                      TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], c->echoOff, buf[i],
                      msgByte(c->mtag, c->msgLen, c->echoOff));
               }
               c->msgBad++;
               c->mismatches++;
            }
            c->echoOff++;
         } else{
            c->mismatches++;   // nothing more was expected: an extra (repeated?) byte
            c->allOk = FALSE;
         }
      }
      c->totalEcho += n;
   }

   void serviceClient(ClientRec* c){
      uint8_t k;
      uint16_t i;
      uint16_t want;
      uint16_t before;
      sock_res_t r;
      uint8_t buf[APP_IO_MAX];
      char txt[2 * APP_IO_MAX + 1];

      if(c->gen != call Transport.generation(c->fd)){
         c->phase = CP_FREE;   // our descriptor was reused: this record is stale
         return;
      }

      // ---- producer: bounded writes from the current offset ----
      if(c->phase == CP_RUNNING){
         for(k = 0; k < APP_BUDGET && c->sendOff < c->msgLen; k++){
            want = c->msgLen - c->sendOff;
            if(want > c->writeChunk){
               want = c->writeChunk;
            }
            for(i = 0; i < want; i++){
               buf[i] = msgByte(c->mtag, c->msgLen, c->sendOff + i);
            }
            before = c->sendOff;
            r = call Transport.write(c->fd, buf, want);
            if(r > 0){
               c->sendOff  += r;   // advance ONLY by the accepted prefix
               c->totalSent += r;
               c->wbLogged = FALSE;
               if(r < want){
                  c->partialWrites++;
                  dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] WRITE requested=%hu accepted=%d PARTIAL: offset %hu->%hu, the %hu-byte suffix is retried later (sent %hu/%hu)\n",
                      TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
                      want, r, before, c->sendOff, want - r, c->sendOff, c->msgLen);
                  break;   // the send buffer is full: try the other sockets
               }
               dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] WRITE requested=%hu accepted=%d (sent %hu/%hu)\n",
                   TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
                   want, r, c->sendOff, c->msgLen);
            } else if(r == SOCK_EWOULDBLOCK){
               c->blockedWrites++;
               if(!c->wbLogged){
                  c->wbLogged = TRUE;
                  dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] WRITE requested=%hu -> WOULD_BLOCK (send buffer full), offset stays %hu\n",
                      TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
                      want, c->sendOff);
               }
               break;
            } else{
               dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c] WRITE -> %s\n", TOS_NODE_ID, c->fd, c->tag[0], c->tag[1],
                   call Transport.resultName(r));
               c->allOk = FALSE;
               break;
            }
            if(c->sendOff == c->msgLen){
               dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] all %hu bytes accepted by the socket (delivery is proven only by the echo)\n",
                   TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
                   c->msgLen);
            }
         }
      }

      // ---- consumer: read the echo while still sending (never write-then-read) ----
      if(c->phase == CP_RUNNING || c->phase == CP_HOLDING || c->phase == CP_CLOSING){
         for(k = 0; k < APP_BUDGET; k++){
            r = call Transport.read(c->fd, buf, c->readChunk);
            if(r > 0){
               checkEcho(c, buf, r);
               toText(buf, r, txt);
               dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] READ count=%d echo=%hu/%hu \"%s\"\n",
                   TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
                   r, c->echoOff, c->msgLen, txt);
               if(c->phase == CP_RUNNING && c->echoOff == c->msgLen){
                  messageDone(c);
                  break;
               }
            } else if(r == SOCK_EWOULDBLOCK){
               c->blockedReads++;
               break;   // open connection, nothing yet: not EOF
            } else if(r == SOCK_EOF){
               if(!c->sawEof){
                  c->sawEof = TRUE;
                  if(c->phase != CP_CLOSING){
                     c->allOk = FALSE;
                  }
                  dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] READ -> EOF (server closed%s)\n",
                      TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
                      (c->phase == CP_CLOSING) ? " after the full echo" : " EARLY: echo incomplete");
               }
               break;
            } else{
               dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c] READ -> %s\n", TOS_NODE_ID, c->fd, c->tag[0], c->tag[1],
                   call Transport.resultName(r));
               break;
            }
         }
      }
   }

   // ======================= server =======================

   void serverSummary(ServerConn* sc, sock_res_t closeResult){
      dbg(APP_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<-%hu:%hhu] SUMMARY received=%hu echoed=%hu lines=%hhu partialEchoWrites=%hu close=%s -> %s\n",
          TOS_NODE_ID, sc->fd, TOS_NODE_ID, sc->localPort, sc->remoteNode, sc->remotePort,
          sc->rxBytes, sc->echoed, sc->lines, sc->partialWrites, call Transport.resultName(closeResult),
          (closeResult == SOCK_OK && sc->rxBytes == sc->echoed) ? "OK" : "INCOMPLETE");
   }

   // write as much of the pending echo as the socket accepts; returns how much it took
   sock_res_t flushEcho(ServerConn* sc){
      sock_res_t r;
      uint8_t want;

      want = sc->pendLen - sc->pendOff;
      r = call Transport.write(sc->fd, &sc->pend[sc->pendOff], want);
      if(r > 0){
         sc->pendOff += r;
         sc->echoed  += r;
         if(r < want){
            sc->partialWrites++;
         }
         if(sc->pendOff == sc->pendLen){
            sc->pendOff = 0;   // whole chunk accepted: the buffer can be reused
            sc->pendLen = 0;
         }
      }
      return r;
   }

   void serviceConn(ServerConn* sc){
      uint8_t k;
      uint16_t i;
      uint8_t left;
      sock_res_t r;
      sock_res_t w;
      char txt[2 * APP_IO_MAX + 1];

      if(sc->gen != call Transport.generation(sc->fd)){
         sc->inUse = FALSE;   // descriptor was reused: stale record
         return;
      }

      for(k = 0; k < APP_BUDGET; k++){
         // 1) first flush the echo suffix that write() did not take last time
         if(sc->pendLen > 0){
            left = sc->pendLen - sc->pendOff;
            r = flushEcho(sc);
            if(r > 0){
               dbg(APP_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<-%hu:%hhu] ECHO flush requested=%hhu accepted=%d%s (echoed %hu)\n",
                   TOS_NODE_ID, sc->fd, TOS_NODE_ID, sc->localPort, sc->remoteNode, sc->remotePort,
                   left, r, (r < left) ? " PARTIAL" : "", sc->echoed);
            } else if(r != SOCK_EWOULDBLOCK){
               dbg(APP_CHANNEL, "node=%hu fd=%hhu ECHO write -> %s\n", TOS_NODE_ID, sc->fd, call Transport.resultName(r));
            }
            if(sc->pendLen > 0){
               break;   // still not all accepted: don't read over the kept suffix
            }
         }

         // 2) read more only when there is room to keep it for the echo
         if(sc->paused || sc->eof){
            break;
         }
         r = call Transport.read(sc->fd, sc->pend, srvReadChunk);
         if(r > 0){
            sc->pendLen = r;
            sc->pendOff = 0;
            sc->rxBytes += r;
            toText(sc->pend, r, txt);
            w = flushEcho(sc);   // echo exactly these bytes on the same socket
            if(w > 0){
               dbg(APP_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<-%hu:%hhu] RECV count=%d \"%s\" ECHO accepted=%d%s (rx %hu, echoed %hu)\n",
                   TOS_NODE_ID, sc->fd, TOS_NODE_ID, sc->localPort, sc->remoteNode, sc->remotePort,
                   r, txt, w, (w < r) ? " PARTIAL: suffix kept" : "", sc->rxBytes, sc->echoed);
            } else{
               dbg(APP_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<-%hu:%hhu] RECV count=%d \"%s\" ECHO %s: kept for later (rx %hu, echoed %hu)\n",
                   TOS_NODE_ID, sc->fd, TOS_NODE_ID, sc->localPort, sc->remoteNode, sc->remotePort,
                   r, txt, call Transport.resultName(w), sc->rxBytes, sc->echoed);
            }
            // newline = message boundary. It can be anywhere in a read, and one
            // read can hold the end of one message and the start of the next,
            // so the line state is per socket. (flushEcho only moved indices:
            // pend[0..r) still holds exactly the bytes just read.)
            for(i = 0; i < (uint16_t) r; i++){
               sc->lineBytes++;
               if(sc->pend[i] == '\n'){
                  sc->lines++;
                  dbg(APP_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<-%hu:%hhu] MESSAGE %hhu complete: %hu bytes including its newline\n",
                      TOS_NODE_ID, sc->fd, TOS_NODE_ID, sc->localPort, sc->remoteNode, sc->remotePort,
                      sc->lines, sc->lineBytes);
                  sc->lineBytes = 0;
               }
            }
            if(sc->pendLen > 0){
               break;   // partial echo: flush first next time
            }
         } else if(r == SOCK_EWOULDBLOCK){
            break;      // open connection, nothing to read yet
         } else if(r == SOCK_EOF){
            sc->eof = TRUE;
            dbg(APP_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<-%hu:%hhu] READ -> EOF (client closed after %hu bytes)\n",
                TOS_NODE_ID, sc->fd, TOS_NODE_ID, sc->localPort, sc->remoteNode, sc->remotePort, sc->rxBytes);
            break;
         } else{
            dbg(APP_CHANNEL, "node=%hu fd=%hhu READ -> %s\n", TOS_NODE_ID, sc->fd, call Transport.resultName(r));
            break;
         }
      }

      // the client is done and every echo byte was handed to the socket: close ours
      if(sc->eof && sc->pendLen == 0 && !sc->closing){
         r = call Transport.close(sc->fd);
         sc->closing = TRUE;
         dbg(APP_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<-%hu:%hhu] CLOSE after EOF -> %s\n",
             TOS_NODE_ID, sc->fd, TOS_NODE_ID, sc->localPort, sc->remoteNode, sc->remotePort,
             call Transport.resultName(r));
      }
   }

   void serviceServer(){
      uint8_t k;
      uint8_t i;
      uint8_t j;
      sock_res_t r;
      ServerConn* sc;
      socket_addr_t remote;

      if(listenFd != NULL_SOCKET && !acceptPaused){
         // bounded: accept whatever is ready now, never wait
         for(k = 0; k < SOCK_MAX_BACKLOG; k++){
            r = call Transport.accept(listenFd);
            if(r <= 0){
               if(r != SOCK_EWOULDBLOCK){
                  dbg(APP_CHANNEL, "node=%hu fd=%hhu accept -> %s\n", TOS_NODE_ID, listenFd, call Transport.resultName(r));
               } else if(k > 0){
                  // (a would-block with nothing accepted is the normal idle case: not logged)
                  dbg(APP_CHANNEL, "node=%hu fd=%hhu accept -> WOULD_BLOCK: no other completed connection waiting (listener stays open)\n",
                      TOS_NODE_ID, listenFd);
               }
               break;
            }
            sc = NULL;
            for(i = 0; i < APP_MAX_SRV; i++){
               if(!srv[i].inUse){
                  sc = &srv[i];
                  break;
               }
            }
            if(sc == NULL){ // cannot happen: one record per descriptor
               call Transport.close(r);
               break;
            }
            memset(sc, 0, sizeof(ServerConn));
            call Transport.getAddrs(r, NULL, &remote);
            sc->inUse      = TRUE;
            sc->fd         = r;
            sc->gen        = call Transport.generation(r);
            sc->localPort  = listenPort;
            sc->remoteNode = remote.addr;
            sc->remotePort = remote.port;
            dbg(APP_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<-%hu:%hhu] SERVER got this fd from accept(fd=%hhu); echo service starts (listener stays open)\n",
                TOS_NODE_ID, sc->fd, TOS_NODE_ID, sc->localPort, sc->remoteNode, sc->remotePort, listenFd);
         }
      }

      // every accepted socket gets a bounded turn, starting point rotates
      for(j = 0; j < APP_MAX_SRV; j++){
         i = (rrServer + j) % APP_MAX_SRV;
         if(srv[i].inUse){
            serviceConn(&srv[i]);
         }
      }
      rrServer = (rrServer + 1) % APP_MAX_SRV;
   }

   // ======================= events =======================

   event void Boot.booted(){
      // The link layer brings the radio up and neighbor discovery starts itself
      dbg(GENERAL_CHANNEL, "Booted\n");
      call appTimer.startPeriodic(APP_TICK_MS);
   }

   // one service pass: bounded work for every socket, then return
   event void appTimer.fired(){
      uint8_t j;
      uint8_t i;

      serviceServer();
      for(j = 0; j < APP_MAX_CLIENTS; j++){
         i = (rrClient + j) % APP_MAX_CLIENTS;
         if(cli[i].phase != CP_FREE){
            serviceClient(&cli[i]);
         }
      }
      rrClient = (rrClient + 1) % APP_MAX_CLIENTS;
   }

   // cmdStreamServer: socket + bind + listen, then the timer services everything
   event void CommandHandler.streamServer(uint8_t port, uint8_t readChunk, uint8_t backlog){
      sock_res_t fd;
      sock_res_t r;
      socket_addr_t addr;

      if(listenFd != NULL_SOCKET){
         dbg(APP_CHANNEL, "node=%hu SERVER already listening on port %hhu\n", TOS_NODE_ID, listenPort);
         return;
      }
      fd = call Transport.socket();
      if(fd <= 0){
         dbg(APP_CHANNEL, "node=%hu SERVER socket() -> %s\n", TOS_NODE_ID, call Transport.resultName(fd));
         return;
      }
      addr.addr = TOS_NODE_ID;
      addr.port = port;
      r = call Transport.bind(fd, &addr);
      if(r == SOCK_OK){
         r = call Transport.listen(fd, (backlog == 0) ? DEFAULT_BACKLOG : backlog);
      }
      if(r != SOCK_OK){
         dbg(APP_CHANNEL, "node=%hu SERVER bind/listen on port %hhu -> %s\n", TOS_NODE_ID, port, call Transport.resultName(r));
         call Transport.close(fd);
         return;
      }
      listenFd     = fd;
      listenGen    = call Transport.generation(fd);
      listenPort   = port;
      srvReadChunk = clampChunk(readChunk, DEFAULT_SRV_READ);
      acceptPaused = FALSE;
      dbg(APP_CHANNEL, "node=%hu fd=%hhu SERVER echo service listening on %hu:%hhu (reads of %hhu bytes, echo buffer %d per socket)\n",
          TOS_NODE_ID, listenFd, TOS_NODE_ID, port, srvReadChunk, APP_IO_MAX);
   }

   // cmdStreamClient: socket + bind + connect, prepare the generator and checker
   event void CommandHandler.streamClient(uint8_t localPort, uint16_t serverNode, uint8_t serverPort, uint8_t *tag,
                                          uint8_t writeChunk, uint8_t readChunk, uint16_t msgLen, uint8_t flags){
      ClientRec* c = NULL;
      sock_res_t fd;
      sock_res_t r;
      socket_addr_t addr;
      uint8_t i;

      if(clientByPort(localPort) != NULL){
         dbg(APP_CHANNEL, "node=%hu CLIENT port %hhu already has a client\n", TOS_NODE_ID, localPort);
         return;
      }
      for(i = 0; i < APP_MAX_CLIENTS; i++){
         if(cli[i].phase == CP_FREE){
            c = &cli[i];
            break;
         }
      }
      if(c == NULL){
         dbg(APP_CHANNEL, "node=%hu CLIENT no free client record (%d)\n", TOS_NODE_ID, APP_MAX_CLIENTS);
         return;
      }

      fd = call Transport.socket();
      if(fd <= 0){
         dbg(APP_CHANNEL, "node=%hu CLIENT socket() -> %s\n", TOS_NODE_ID, call Transport.resultName(fd));
         return;
      }
      addr.addr = TOS_NODE_ID;
      addr.port = localPort;
      r = call Transport.bind(fd, &addr);   // explicit bind: distinct local ports per connection
      if(r == SOCK_OK){
         addr.addr = serverNode;
         addr.port = serverPort;
         r = call Transport.connect(fd, &addr);   // starts the handshake only
      }
      if(r != SOCK_OK){
         dbg(APP_CHANNEL, "node=%hu fd=%d CLIENT bind/connect %hhu->%hu:%hhu -> %s\n",
             TOS_NODE_ID, fd, localPort, serverNode, serverPort, call Transport.resultName(r));
         call Transport.close(fd);
         return;
      }

      memset(c, 0, sizeof(ClientRec));
      c->phase      = CP_CONNECTING;
      c->fd         = fd;
      c->gen        = call Transport.generation(fd);
      c->localPort  = localPort;
      c->serverNode = serverNode;
      c->serverPort = serverPort;
      c->tag[0]     = tagChar(tag[0]);
      c->mtag[0]    = c->tag[0];
      c->tag[1]     = tagChar(tag[1]);
      c->mtag[1]    = c->tag[1];
      c->writeChunk = clampChunk(writeChunk, DEFAULT_WRITE_CHUNK);
      c->readChunk  = clampChunk(readChunk, DEFAULT_READ_CHUNK);
      c->msgLen     = clampLen(msgLen);
      c->msgNo      = 1;
      c->hold       = (flags & CF_HOLD) != 0;
      c->allOk      = TRUE;
      dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] CLIENT prepared: message %hu bytes (\"%c%c@0000 %c%c@0008 ...\" + LF), write<=%hhu read<=%hhu hold=%s\n",
          TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, localPort, serverNode, serverPort,
          c->msgLen, c->tag[0], c->tag[1], c->tag[0], c->tag[1], c->writeChunk, c->readChunk,
          c->hold ? "yes" : "no");
   }

   // cmdStreamStart: release a prepared client (deferred until it is established)
   event void CommandHandler.streamStart(uint8_t localPort){
      ClientRec* c;

      c = clientByPort(localPort);
      if(c == NULL){
         dbg(APP_CHANNEL, "node=%hu START: no client on port %hhu\n", TOS_NODE_ID, localPort);
         return;
      }
      c->startReq = TRUE;
      if(c->phase == CP_WAIT_START){
         c->phase = CP_RUNNING;
         dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] START sending %hu bytes\n",
             TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort, c->msgLen);
      } else{
         dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c] START noted; sending begins once connected\n",
             TOS_NODE_ID, c->fd, c->tag[0], c->tag[1]);
      }
   }

   // cmdStreamSend: another short newline-terminated message on a held-open client
   event void CommandHandler.streamSend(uint8_t localPort, uint8_t *tag, uint16_t msgLen){
      ClientRec* c;

      c = clientByPort(localPort);
      if(c == NULL || c->phase != CP_HOLDING){
         dbg(APP_CHANNEL, "node=%hu SEND: no held-open client on port %hhu\n", TOS_NODE_ID, localPort);
         return;
      }
      c->mtag[0]  = tagChar(tag[0]);
      c->mtag[1]  = tagChar(tag[1]);
      c->msgLen   = clampLen(msgLen);
      c->msgNo++;
      c->sendOff  = 0;
      c->echoOff  = 0;
      c->msgBad   = 0;
      c->wbLogged = FALSE;
      c->hold     = FALSE;   // close normally after this message
      c->phase    = CP_RUNNING;
      dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] SEND message %hhu (%hu bytes, \"%c%c@0000 ...\" + LF) on the still-open connection\n",
          TOS_NODE_ID, c->fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
          c->msgNo, c->msgLen, c->mtag[0], c->mtag[1]);
   }

   // cmdStreamClose: close a held-open client now
   event void CommandHandler.streamClose(uint8_t localPort){
      ClientRec* c;

      c = clientByPort(localPort);
      if(c == NULL || (c->phase != CP_HOLDING && c->phase != CP_RUNNING && c->phase != CP_WAIT_START)){
         dbg(APP_CHANNEL, "node=%hu CLOSE: no open client on port %hhu\n", TOS_NODE_ID, localPort);
         return;
      }
      startClose(c);
   }

   // pause/resume app reads on ONE accepted socket, named by its full tuple.
   // remoteNode 0 = pause/resume accept() on the listener itself.
   void setPause(uint8_t localPort, uint16_t remoteNode, uint8_t remotePort, bool pause){
      ServerConn* sc;

      if(remoteNode == 0){
         if(listenFd == NULL_SOCKET || listenPort != localPort){
            dbg(APP_CHANNEL, "node=%hu no listener on port %hhu\n", TOS_NODE_ID, localPort);
            return;
         }
         acceptPaused = pause;
         dbg(APP_CHANNEL, "node=%hu fd=%hhu listener %hu:%hhu: accept() %s (handshakes still complete and wait as READY_TO_ACCEPT)\n",
             TOS_NODE_ID, listenFd, TOS_NODE_ID, localPort, pause ? "PAUSED" : "RESUMED");
         return;
      }
      sc = srvByTuple(localPort, remoteNode, remotePort);
      if(sc == NULL){
         dbg(APP_CHANNEL, "node=%hu no accepted socket %hu:%hhu<-%hu:%hhu\n", TOS_NODE_ID, TOS_NODE_ID, localPort, remoteNode, remotePort);
         return;
      }
      sc->paused = pause;
      dbg(APP_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<-%hu:%hhu] app reads %s (transport keeps ACKing; other sockets unaffected)\n",
          TOS_NODE_ID, sc->fd, TOS_NODE_ID, localPort, remoteNode, remotePort, pause ? "PAUSED" : "RESUMED");
   }

   event void CommandHandler.pauseConsumer(uint8_t localPort, uint16_t remoteNode, uint8_t remotePort){
      setPause(localPort, remoteNode, remotePort, TRUE);
   }

   event void CommandHandler.resumeConsumer(uint8_t localPort, uint16_t remoteNode, uint8_t remotePort){
      setPause(localPort, remoteNode, remotePort, FALSE);
   }

   event void CommandHandler.socketDump(){
      call Transport.dump();
   }

   // cmdStreamStop: close the listener. Accepted sockets keep running.
   event void CommandHandler.streamStop(uint8_t port){
      sock_res_t r;

      if(listenFd == NULL_SOCKET || listenPort != port){
         dbg(APP_CHANNEL, "node=%hu STOP: no listener on port %hhu\n", TOS_NODE_ID, port);
         return;
      }
      r = call Transport.close(listenFd);
      dbg(APP_CHANNEL, "node=%hu fd=%hhu SERVER listener %hu:%hhu closed -> %s (no new accepts; accepted sockets keep echoing)\n",
          TOS_NODE_ID, listenFd, TOS_NODE_ID, port, call Transport.resultName(r));
      listenFd = NULL_SOCKET;
   }

   // ---- socket events ----

   event void Transport.connectDone(socket_t fd, sock_res_t result){
      ClientRec* c;
      sock_res_t r0;
      sock_res_t w0;
      sock_res_t r1;
      sock_res_t w1;
      uint8_t tmp[1];

      c = clientByFd(fd);
      if(c == NULL || c->phase != CP_CONNECTING){
         return;
      }
      if(result != SOCK_OK){
         r1 = call Transport.read(fd, tmp, 1);
         w1 = call Transport.write(fd, tmp, 1);
         dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] CONNECT FAILED (%s); read -> %s, write -> %s\n",
             TOS_NODE_ID, fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
             call Transport.resultName(result), call Transport.resultName(r1), call Transport.resultName(w1));
         r0 = call Transport.close(fd);
         dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c] close after failure -> %s; SUMMARY -> FAILURE (connection failed)\n",
             TOS_NODE_ID, fd, c->tag[0], c->tag[1], call Transport.resultName(r0));
         c->phase = CP_FREE;
         return;
      }

      // open connection, nothing sent yet: zero-length calls return 0 and an
      // empty read is WOULD_BLOCK, not EOF
      r0 = call Transport.read(fd, tmp, 0);
      w0 = call Transport.write(fd, tmp, 0);
      r1 = call Transport.read(fd, tmp, 1);
      if(r1 > 0){
         checkEcho(c, tmp, r1);   // (cannot happen before we send, but never drop a byte)
      }
      dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c %hu:%hhu->%hu:%hhu] CONNECTED; checks: read(len 0)=%d write(len 0)=%d read(empty)=%s\n",
          TOS_NODE_ID, fd, c->tag[0], c->tag[1], TOS_NODE_ID, c->localPort, c->serverNode, c->serverPort,
          r0, w0, call Transport.resultName(r1));
      if(c->startReq){
         c->phase = CP_RUNNING;
         dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c] START sending %hu bytes\n", TOS_NODE_ID, fd, c->tag[0], c->tag[1], c->msgLen);
      } else{
         c->phase = CP_WAIT_START;
      }
   }

   event void Transport.acceptReady(socket_t lfd){
      dbg(APP_CHANNEL, "node=%hu fd=%hhu ACCEPT_READY notification: a completed connection is waiting%s\n",
          TOS_NODE_ID, lfd, acceptPaused ? " (accepts paused)" : " (accepted on the next service pass)");
   }

   event void Transport.connFailed(socket_t fd){
      ClientRec* c;
      ServerConn* sc;
      sock_res_t r;
      uint8_t tmp[1];

      c = clientByFd(fd);
      if(c != NULL){
         r = call Transport.read(fd, tmp, 1);
         dbg(APP_CHANNEL, "node=%hu fd=%hhu [%c%c] CONNECTION FAILED; read -> %s\n", TOS_NODE_ID, fd, c->tag[0], c->tag[1],
             call Transport.resultName(r));
         call Transport.close(fd);
         clientSummary(c, SOCK_ECONNFAIL);
         c->phase = CP_FREE;
         return;
      }
      sc = srvByFd(fd);
      if(sc != NULL){
         dbg(APP_CHANNEL, "node=%hu fd=%hhu [%hu:%hhu<-%hu:%hhu] CONNECTION FAILED\n",
             TOS_NODE_ID, fd, TOS_NODE_ID, sc->localPort, sc->remoteNode, sc->remotePort);
         call Transport.close(fd);
         serverSummary(sc, SOCK_ECONNFAIL);
         sc->inUse = FALSE;
      }
   }

   // close finished: the descriptor is invalid from here on
   event void Transport.closeDone(socket_t fd, sock_res_t result){
      ClientRec* c;
      ServerConn* sc;

      c = clientByFd(fd);
      if(c != NULL){
         clientSummary(c, result);
         c->phase = CP_FREE;
         return;
      }
      sc = srvByFd(fd);
      if(sc != NULL){
         serverSummary(sc, result);
         sc->inUse = FALSE;
      }
   }

   // ======================= API test harness (local calls only) =======================

   void expect(char* what, sock_res_t got, sock_res_t want){
      tTotal++;
      if(got == want){
         tPass++;
      }
      dbg(APP_CHANNEL, "node=%hu APITEST %s -> %s(%d), expected %s: %s\n", TOS_NODE_ID, what,
          (got > 0) ? "COUNT/FD" : call Transport.resultName(got), got,
          call Transport.resultName(want), (got == want) ? "PASS" : "FAIL");
   }

   void expectFd(char* what, sock_res_t got){
      tTotal++;
      if(got > 0){
         tPass++;
      }
      dbg(APP_CHANNEL, "node=%hu APITEST %s -> fd=%d: %s\n", TOS_NODE_ID, what, got, (got > 0) ? "PASS" : "FAIL");
   }

   event void CommandHandler.socketTest(){
      sock_res_t a;
      sock_res_t b;
      sock_res_t r;
      sock_res_t extra[MAX_NUM_OF_SOCKETS + 1];
      socket_addr_t addr;
      uint8_t buf[4];
      uint8_t n = 0;
      uint8_t i;

      tPass = 0;
      tTotal = 0;
      dbg(APP_CHANNEL, "node=%hu APITEST start: local socket calls only (no packets)\n", TOS_NODE_ID);

      // invalid descriptors
      expect("read(fd=0)", call Transport.read(0, buf, 4), SOCK_EBADF);
      expect("write(fd=99)", call Transport.write(99, buf, 4), SOCK_EBADF);
      a = call Transport.socket();
      expectFd("socket()", a);
      expect("close(new socket)", call Transport.close(a), SOCK_OK);
      expect("read(closed fd) [stale descriptor]", call Transport.read(a, buf, 4), SOCK_EBADF);
      expect("close(closed fd) again", call Transport.close(a), SOCK_EBADF);

      // bind: address checks and an occupied port
      a = call Transport.socket();
      b = call Transport.socket();
      addr.addr = TOS_NODE_ID;
      addr.port = 200;
      expect("bind(a, this:200)", call Transport.bind(a, &addr), SOCK_OK);
      expect("bind(b, this:200) [occupied port]", call Transport.bind(b, &addr), SOCK_EADDRINUSE);
      addr.addr = TOS_NODE_ID + 1;
      addr.port = 201;
      expect("bind(b, other node:201) [not this node]", call Transport.bind(b, &addr), SOCK_EINVAL);
      addr.addr = TOS_NODE_ID;
      addr.port = 0;
      expect("bind(b, this:0) [invalid port]", call Transport.bind(b, &addr), SOCK_EINVAL);
      addr.port = ROOT_SOCKET_PORT;
      expect("bind(b, this:255) [reserved port]", call Transport.bind(b, &addr), SOCK_EINVAL);
      addr.port = 202;
      expect("bind(a, this:202) [already bound]", call Transport.bind(a, &addr), SOCK_EINVAL);

      // listen / accept
      expect("listen(b) [unbound]", call Transport.listen(b, 2), SOCK_EINVAL);
      expect("accept(a) [bound, not listening]", call Transport.accept(a), SOCK_EINVAL);
      expect("listen(a, backlog 0)", call Transport.listen(a, 0), SOCK_EINVAL);
      expect("listen(a, 2)", call Transport.listen(a, 2), SOCK_OK);
      expect("accept(a) [nothing ready, returns at once]", call Transport.accept(a), SOCK_EWOULDBLOCK);
      expect("read(listener)", call Transport.read(a, buf, 4), SOCK_EINVAL);
      expect("write(listener)", call Transport.write(a, buf, 4), SOCK_EINVAL);

      // connect argument / state checks
      addr.addr = (TOS_NODE_ID == 3) ? 1 : 3;
      addr.port = 41;
      expect("connect(b) [unbound]", call Transport.connect(b, &addr), SOCK_EINVAL);
      addr.addr = TOS_NODE_ID;
      addr.port = 201;
      expect("bind(b, this:201)", call Transport.bind(b, &addr), SOCK_OK);
      addr.port = 41;
      expect("connect(b, this node) [self]", call Transport.connect(b, &addr), SOCK_EINVAL);
      addr.addr = (TOS_NODE_ID == 3) ? 1 : 3;
      addr.port = 0;
      expect("connect(b, port 0)", call Transport.connect(b, &addr), SOCK_EINVAL);
      expect("read(b) [bound, not connected]", call Transport.read(b, buf, 4), SOCK_EINVAL);

      // descriptor-table exhaustion, then cleanup and reuse
      r = SOCK_OK;
      for(i = 0; i <= MAX_NUM_OF_SOCKETS; i++){
         r = call Transport.socket();
         if(r <= 0){
            break;
         }
         extra[n++] = r;
      }
      expect("socket() with the table full", r, SOCK_ENORES);
      dbg(APP_CHANNEL, "node=%hu APITEST table: %hhu more descriptors fit next to a and b -> capacity %d reached\n",
          TOS_NODE_ID, n, MAX_NUM_OF_SOCKETS);
      for(i = 0; i < n; i++){
         call Transport.close(extra[i]);
      }
      expect("close(listener a)", call Transport.close(a), SOCK_OK);
      expect("close(bound b)", call Transport.close(b), SOCK_OK);
      r = call Transport.socket();
      expectFd("socket() after cleanup [capacity reusable]", r);
      call Transport.close(r);

      dbg(APP_CHANNEL, "node=%hu APITEST done: %hhu/%hhu checks passed\n", TOS_NODE_ID, tPass, tTotal);
   }

   // ======================= Projects 1-2 (unchanged) =======================

   event void CommandHandler.ping(uint16_t destination, uint8_t *payload){
      dbg(GENERAL_CHANNEL, "PING EVENT \n");

      // ping to self never goes on the radio
      if(destination == TOS_NODE_ID){
         dbg(ROUTING_CHANNEL, "Ping to self, delivered locally: %s\n", payload);
         return;
      }

      // routed, not flooded
      call IP.send(destination, PROTOCOL_PING, payload, PACKET_MAX_PAYLOAD_SIZE);
   }

   event void Flooding.receive(pack* msg){
      uint16_t seq;

      if(msg->protocol == PROTOCOL_PING){
         dbg(FLOODING_CHANNEL, "PING from %hu arrived. Payload: %s\n", msg->src, msg->payload);

         // Answer the original sender
         seq = call Flooding.send(msg->src, PROTOCOL_PINGREPLY, (uint8_t*) msg->payload, PACKET_MAX_PAYLOAD_SIZE);
         dbg(FLOODING_CHANNEL, "Sent PINGREPLY to %hu (seq %hu)\n", msg->src, seq);

      } else if(msg->protocol == PROTOCOL_PINGREPLY){
         // A reply ends the exchange
         dbg(FLOODING_CHANNEL, "PINGREPLY from %hu arrived\n", msg->src);
      }
   }

   event void NeighborDiscovery.neighborAdded(uint16_t id){}

   event void NeighborDiscovery.neighborLost(uint16_t id){}

   event void NeighborDiscovery.linkCostChanged(uint16_t id, uint8_t cost){}

   // a routed packet for this node arrived (transport segments go to TransportP instead)
   event void IP.receive(pack* msg){
      if(msg->protocol == PROTOCOL_PING){
         dbg(ROUTING_CHANNEL, "PING from %hu arrived. Payload: %s\n", msg->src, msg->payload);
         // reply is routed too
         call IP.send(msg->src, PROTOCOL_PINGREPLY, (uint8_t*) msg->payload, PACKET_MAX_PAYLOAD_SIZE);

      } else if(msg->protocol == PROTOCOL_PINGREPLY){
         dbg(ROUTING_CHANNEL, "PINGREPLY from %hu arrived\n", msg->src);
      }
   }

   event void CommandHandler.pingTTL(uint16_t destination, uint8_t ttl, uint8_t *payload){
      dbg(ROUTING_CHANNEL, "PING to %hu with TTL %hhu\n", destination, ttl);
      call IP.sendTTL(destination, PROTOCOL_PING, ttl, payload, PACKET_MAX_PAYLOAD_SIZE);
   }

   event void CommandHandler.printNeighbors(){
      call NeighborDiscovery.printNeighbors();
   }

   event void CommandHandler.printRouteTable(){
      call DistanceVector.printTable();
   }

   event void CommandHandler.printLinkState(){}

   event void CommandHandler.printDistanceVector(){}

   // TEST ONLY: set a drop rule on this node's IP forwarding path
   event void CommandHandler.setDropRule(uint16_t src, uint8_t flags, uint16_t value, uint8_t count){
      call IP.setTestDrop(src, flags, value, count);
   }

   event void CommandHandler.setAppServer(){}

   event void CommandHandler.setAppClient(){}
}
