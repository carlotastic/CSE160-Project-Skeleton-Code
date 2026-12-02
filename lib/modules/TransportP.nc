#include "../../includes/packet.h"
#include "../../includes/channels.h"
#include "../../includes/protocol.h"
#include "../../includes/tcp.h"
#include <Timer.h>

module TransportP{
   provides interface TCP;
   uses interface IP;
   uses interface Timer<TMilli> as tickTimer;
   uses interface Boot;

}


implementation{
   tcpConn conns[MAX_CONNECTIONS];

   char* stateName(uint8_t s){
      switch(s){
         case TCP_CLOSED:      return "CLOSED";
         case TCP_LISTEN:      return "LISTEN";
         case TCP_SYN_SENT:    return "SYN_SENT";
         case TCP_SYN_RCVD:    return "SYN_RCVD";
         case TCP_ESTABLISHED: return "ESTABLISHED";
         case TCP_FIN_WAIT_1:  return "FIN_WAIT_1";
         case TCP_FIN_WAIT_2:  return "FIN_WAIT_2";
         case TCP_CLOSE_WAIT:  return "CLOSE_WAIT";
         case TCP_LAST_ACK:    return "LAST_ACK";
         case TCP_TIME_WAIT:   return "TIME_WAIT";
         default:              return "?";
      }
   }

   void flagStr(uint8_t f, char* out){
      out[0] = '\0';
      if (f & TCP_FLAG_SYN) strcat(out, "SYN+");
      if (f & TCP_FLAG_ACK) strcat(out, "ACK+");
      if (f & TCP_FLAG_DATA) strcat(out, "DATA+");
      if (f & TCP_FLAG_FIN) strcat(out, "FIN+");
      if(out[0] != '\0'){
         out[strlen(out) - 1] = '\0';
      } else {
         strcat(out, "NONE");
      }
    }


   int8_t findExact(uint8_t localPort, uint16_t remoteAddr, uint8_t remotePort){
      uint8_t i;
      for(i = 0; i < MAX_CONNECTIONS; i++){
         if(conns[i].state != TCP_CLOSED && conns[i].state != TCP_LISTEN
            && conns[i].localPort == localPort
            && conns[i].remoteAddr == remoteAddr
            && conns[i].remotePort == remotePort){
            return i;
         }
      }
      return -1;
   }

   // Project 4: listeners live in the socket layer (SocketP), not here, so a
   // listener costs a small descriptor entry instead of a full record with two
   // 128-byte buffers. Every record in conns[] is a real connection.

   // a free record, without claiming it yet
   int8_t findFree(){
      uint8_t i;
      for(i = 0; i < MAX_CONNECTIONS; i++){
         if(conns[i].state == TCP_CLOSED){
            return i;
         }
      }
      return -1;
   }

   // claim a record: zero it (the caller sets its state right after)
   void initConn(uint8_t id){
      memset(&conns[id], 0, sizeof(tcpConn));
      dbg(TRANSPORT_CHANNEL, "conn=%hhu allocated\n", id);
   }

   int8_t allocConn(){ // allocating a connection record
      int8_t id;
      id = findFree();
      if(id < 0){
         dbg(TRANSPORT_CHANNEL, "Connection table full (%d records)\n", MAX_CONNECTIONS);
         return -1;
      }
      initConn(id);
      return id;
   }

   // log every congestion-window change (used for the cwnd plot)
   void logCwnd(uint8_t id, char* reason){
      dbg(CWND_CHANNEL, "conn=%hhu CWND cwnd=%hu ssthresh=%hu inflight=%hu %s\n",
          id, conns[id].cwnd, conns[id].ssthresh,
          (uint16_t)(conns[id].sndNxt - conns[id].sndUna), reason);
   }

   void setState(uint8_t id, uint8_t s){
      dbg(TRANSPORT_CHANNEL, "conn=%hhu %hu:%hhu->%hu:%hhu %s -> %s\n",
         id, TOS_NODE_ID, conns[id].localPort, conns[id].remoteAddr, conns[id].remotePort,
         stateName(conns[id].state), stateName(s));
      conns[id].state = s;

      // a new connection starts with a 1-segment congestion window (slow start)
      if(s == TCP_ESTABLISHED){
         conns[id].cwnd     = TCP_MAX_DATA;
         conns[id].ssthresh = TCP_INIT_SSTHRESH;
         conns[id].caAcked  = 0;
         conns[id].dupAcks  = 0;
         conns[id].recover  = 0;
         if(USE_CONGESTION_CONTROL){
            logCwnd(id, "start (slow start)");
         }
      }
   }

   uint8_t freeRecvSpace(uint8_t id){
      return TCP_BUFFER_SIZE - conns[id].rcvCount;
   }

   // sending a packet with flags and stuff
   void sendSegment(uint8_t id, uint8_t flags, uint16_t seq, uint8_t* data, uint8_t len){
      tcpSegment seg; // segment to send
      tcpConn* c; // connection record
      char fl[20]; // flag

      c = &conns[id]; // set the connection record pointer to what was given
      memset(&seg, 0, sizeof(tcpSegment));
      seg.srcPort  = c->localPort;
      seg.destPort = c->remotePort;
      seg.flags    = flags;
      seg.seq      = seq;
      seg.ack      = c->rcvNxt; // always tell them what we expect next
      seg.window   = freeRecvSpace(id); // and how much room we have
      seg.len      = len;
      if(len > 0){
         memcpy(seg.data, data, len);
      }

      flagStr(flags, fl);
      dbg(TCP_DETAIL_CHANNEL, "conn=%hhu %hu:%hhu->%hu:%hhu TX %s seq=%hu ack=%hu len=%hhu wnd=%hhu\n",
          id, TOS_NODE_ID, c->localPort, c->remoteAddr, c->remotePort,
          fl, seq, (uint16_t) seg.ack, len, (uint8_t) seg.window);

      // a fresh IP packet every time: current route, new TTL (spec requirement)
      if(call IP.send(c->remoteAddr, PROTOCOL_TCP, (uint8_t*) &seg, sizeof(tcpSegment)) != SUCCESS){
         dbg(TRANSPORT_CHANNEL, "conn=%hhu send failed (no route or queue full), timer will retry\n", id);
      }
   }


   // start (or restart) the retransmit timer for this connection
   void startTimer(uint8_t id){
      conns[id].deadline = call tickTimer.getNow() + TCP_RTO_MS;
   }

   // the thing we were waiting for arrived: stop the timer and reset retries
   void stopTimer(uint8_t id){
      conns[id].deadline = 0;
      conns[id].retries = 0;
   }

   // give up on a connection: free the record and tell the app
   void failConn(uint8_t id){
      uint8_t oldState;

      oldState = conns[id].state;
      dbg(TRANSPORT_CHANNEL, "conn=%hhu FAILED in %s, releasing record\n", id, stateName(oldState));
      setState(id, TCP_CLOSED);   // CLOSED = record is free again

      if(oldState == TCP_SYN_SENT){
         signal TCP.connectDone(id, FAIL); // client never connected
      } else{
         // was connected (or half-open in SYN_RCVD): the socket layer releases the
         // descriptor it reserved for this record
         signal TCP.closed(id, FAIL);
      }
   }


   // CONGESTION SIGNAL -> multiplicative decrease
   // timeout = severe (back to 1 segment), 3 duplicate ACKs = mild (halve)
   void cutWindow(uint8_t id, bool timeout){
      tcpConn* c;
      uint16_t inFlight;

      c = &conns[id];
      inFlight = c->sndNxt - c->sndUna;

      c->ssthresh = inFlight / 2;
      if(c->ssthresh < 2 * TCP_MAX_DATA){
         c->ssthresh = 2 * TCP_MAX_DATA;     // never below 2 segments
      }
      if(timeout){
         c->cwnd = TCP_MAX_DATA;             // start over with slow start
         logCwnd(id, "LOSS (timeout): cwnd back to 1 segment");
      } else{
         c->cwnd = c->ssthresh;              // cut in half
         logCwnd(id, "LOSS (3 duplicate ACKs): cwnd halved");
      }
      c->caAcked = 0;
      c->dupAcks = 0;
   }

   // new data was ACKed -> grow the window
   void growWindow(uint8_t id, uint16_t acked){
      tcpConn* c;

      c = &conns[id];
      if(c->cwnd < c->ssthresh){
         // SLOW START: +1 segment per ACK (doubles every round trip)
         c->cwnd += (acked < TCP_MAX_DATA) ? acked : TCP_MAX_DATA;
         if(c->cwnd > TCP_BUFFER_SIZE){ c->cwnd = TCP_BUFFER_SIZE; }
         logCwnd(id, "slow start");
      } else{
         // ADDITIVE INCREASE: +1 segment per full window of ACKed bytes
         c->caAcked += acked;
         if(c->caAcked >= c->cwnd){
            c->caAcked -= c->cwnd;
            c->cwnd += TCP_MAX_DATA;
            if(c->cwnd > TCP_BUFFER_SIZE){ c->cwnd = TCP_BUFFER_SIZE; }
            logCwnd(id, "additive increase");
         }
      }
   }


   // sender side 

   // an ACK from the other side: free the bytes it covers
   void handleAck(uint8_t id, tcpSegment* seg){
      tcpConn* c;
      uint16_t ack;

      c = &conns[id];
      ack = seg->ack;

      // only trust ACKs between what's already ACKed and what we actually sent
      if(ack >= c->sndUna && ack <= c->sndNxt){
         // EXTRA CREDIT: a duplicate ACK = same ack number, no new data ACKed,
         // window unchanged, and we still have data in flight -> a segment was probably lost
         if(USE_CONGESTION_CONTROL && ack == c->sndUna && c->sndNxt != c->sndUna
            && seg->flags == TCP_FLAG_ACK && seg->window == c->peerWindow
            && c->sndUna >= c->recover){
            c->dupAcks++;
            if(c->dupAcks == TCP_DUPACK_THRESHOLD){
               dbg(TRANSPORT_CHANNEL, "conn=%hhu 3 duplicate ACKs for %hu: fast retransmit\n", id, ack);
               cutWindow(id, FALSE);
               c->recover = c->sndNxt;   // ignore older duplicates until we pass this point
               c->sndNxt = c->sndUna;    // resend from the oldest unACKed byte (trySend runs after)
               startTimer(id);
            }
         }

         c->peerWindow = seg->window; // newest valid window
         c->retries = 0;
         if(ack > c->sndUna){
            if(USE_CONGESTION_CONTROL){
               growWindow(id, ack - c->sndUna);   // new data ACKed: grow cwnd
               c->dupAcks = 0;
            }
            c->sndUna = ack; // bytes before ack are confirmed: space is free
            stopTimer(id); // what we waited for arrived
            dbg(TCP_DETAIL_CHANNEL, "conn=%hhu ACK %hu accepted, in flight=%hu, peer wnd=%hhu\n",
                id, ack, (uint16_t)(c->sndNxt - c->sndUna), c->peerWindow);
            if(c->sndNxt != c->sndUna){
               startTimer(id); // still something in flight
            }
         }
      } else{
         dbg(TRANSPORT_CHANNEL, "conn=%hhu ignoring impossible ACK %hu (una=%hu nxt=%hu)\n",
             id, ack, c->sndUna, c->sndNxt);
      }
   }

   // once all data is ACKed and the app asked to close, send our FIN
   void maybeSendFin(uint8_t id){
      tcpConn* c;

      c = &conns[id];
      if(!c->closeAsked || c->sndUna != c->sndEnd){
         return; // not asked to close, or data still unACKed
      }
      if(c->state == TCP_ESTABLISHED){
         setState(id, TCP_FIN_WAIT_1); // we close first (client)
      } else if(c->state == TCP_CLOSE_WAIT && c->rcvCount == 0){
         setState(id, TCP_LAST_ACK); // they closed first, our app read everything
      } else{
         return;
      }
      c->finSeq = c->sndEnd; // the FIN uses the next sequence number
      c->sndNxt = c->finSeq + 1;
      sendSegment(id, TCP_FLAG_FIN, c->finSeq, NULL, 0);
      startTimer(id);
   }

   // send as many data segments as the windows allow (SLIDING WINDOW)
   void trySend(uint8_t id){
      tcpConn* c;
      uint16_t inFlight;
      uint16_t queued;
      uint16_t limit;
      uint16_t room;
      uint8_t len;
      uint8_t i;
      uint8_t data[TCP_MAX_DATA];

      c = &conns[id];
      if(c->state != TCP_ESTABLISHED && c->state != TCP_CLOSE_WAIT){
         return;
      }

      while(TRUE){
         inFlight = c->sndNxt - c->sndUna; // sent, not ACKed yet
         queued   = c->sndEnd - c->sndNxt; // written by the app, not sent yet

         if(queued == 0){
            maybeSendFin(id); // nothing left to send: maybe close
            return;
         }

         // limit = the smaller of our sending window and the receiver's free space.
         // sending window = fixed 44 bytes, or the congestion window (extra credit)
         limit = TCP_SEND_WINDOW;
         if(USE_CONGESTION_CONTROL){
            limit = c->cwnd;
         }
         if(c->peerWindow < limit){
            limit = c->peerWindow;
         }

         if(inFlight >= limit){
            // window is 0 and nothing is in flight: no ACK will ever come by itself,
            // so start the timer. When it fires, onTimeout sends a probe.
            if(limit == 0 && c->deadline == 0){
               dbg(TRANSPORT_CHANNEL, "conn=%hhu peer window is 0: no new data, probe timer started\n", id);
               startTimer(id);
            }
            return; // window full: wait for an ACK
         }
         room = limit - inFlight;

         // segment size = smallest of: max segment, what's queued, what the window allows
         len = TCP_MAX_DATA;
         if(queued < len){ len = queued; }
         if(room < len)  { len = room; }

         for(i = 0; i < len; i++){
            data[i] = c->sendBuf[(c->sndNxt + i) % TCP_BUFFER_SIZE];
         }

         dbg(TCP_DETAIL_CHANNEL, "conn=%hhu DATA_TX seq=%hu len=%hhu outstanding=%hu peerWnd=%hhu\n",
             id, c->sndNxt, len, (uint16_t)(inFlight + len), c->peerWindow);
         sendSegment(id, TCP_FLAG_DATA, c->sndNxt, data, len);

         // the timer tracks the OLDEST unACKed segment: start it if nothing was in flight
         if(inFlight == 0){
            startTimer(id);
         }
         c->sndNxt += len;
      }
   }




   // receiver side 

   // a data segment: keep it only if it's exactly the next byte we expect
   void handleData(uint8_t id, tcpSegment* seg){
      tcpConn* c;
      uint8_t i;

      c = &conns[id];
      if(seg->seq != c->rcvNxt){
         dbg(TRANSPORT_CHANNEL, "conn=%hhu DATA seq=%hu but expected %hu: discarding (duplicate or out of order)\n",
             id, (uint16_t) seg->seq, c->rcvNxt);
      } else if(seg->len > freeRecvSpace(id)){
         dbg(TRANSPORT_CHANNEL, "conn=%hhu DATA seq=%hu len=%hhu doesn't fit (free %hhu): discarding\n",
             id, (uint16_t) seg->seq, (uint8_t) seg->len, freeRecvSpace(id));
      } else{
         for(i = 0; i < seg->len; i++){
            c->rcvBuf[(c->rcvNxt + i) % TCP_BUFFER_SIZE] = seg->data[i];
         }
         c->rcvNxt   += seg->len;
         c->rcvCount += seg->len;
         dbg(TCP_DETAIL_CHANNEL, "conn=%hhu DATA seq=%hu len=%hhu accepted, stored=%hhu\n",
             id, (uint16_t) seg->seq, (uint8_t) seg->len, c->rcvCount);
      }
      // ALWAYS answer with the current cumulative ACK, even for discarded segments
      sendSegment(id, TCP_FLAG_ACK, c->sndNxt, NULL, 0);
   }

   // a FIN: accept it only if every earlier byte has arrived. Returns TRUE if it's new.
   bool acceptFin(uint8_t id, tcpSegment* seg){
      tcpConn* c;

      c = &conns[id];
      if(seg->seq == c->rcvNxt){
         c->rcvNxt++;                                       // the FIN uses one number
         c->finRcvd = TRUE;                                 // read() reports EOF once rcvCount is 0
         sendSegment(id, TCP_FLAG_ACK, c->sndNxt, NULL, 0);
         return TRUE;
      }
      // a repeated FIN (our ACK was lost) or an early FIN (data missing): repeat our ACK
      dbg(TRANSPORT_CHANNEL, "conn=%hhu FIN seq=%hu not new (expected %hu), re-ACKing\n",
          id, (uint16_t) seg->seq, c->rcvNxt);
      sendSegment(id, TCP_FLAG_ACK, c->sndNxt, NULL, 0);
      return FALSE;
   }




   //  finishing a close 

   void enterTimeWait(uint8_t id){
      setState(id, TCP_TIME_WAIT);
      conns[id].retries = 0;
      conns[id].deadline = call tickTimer.getNow() + TCP_TIME_WAIT_MS;
   }

   void finishClose(uint8_t id){
      dbg(TRANSPORT_CHANNEL, "conn=%hhu closed cleanly, releasing record\n", id);
      setState(id, TCP_CLOSED);
      signal TCP.closed(id, SUCCESS);
   }

   //the server side of a new connection

   // a SYN with no existing record: make a NEW record if the socket layer has a
   // listener for this port with room (the listener itself is not touched)
   void acceptSyn(uint16_t fromAddr, tcpSegment* seg){
      int8_t id;
      tcpConn* c;

      id = findFree();
      if(id < 0){
         dbg(TRANSPORT_CHANNEL, "No free record for SYN %hu:%hhu -> port %hhu, ignoring (the client will retry)\n",
             fromAddr, (uint8_t) seg->srcPort, (uint8_t) seg->destPort);
         return;
      }
      // the socket layer checks listener, backlog and descriptor space, and reserves
      // a descriptor for record `id` if it says yes
      if(!signal TCP.incoming(id, seg->destPort, fromAddr, seg->srcPort)){
         dbg(TRANSPORT_CHANNEL, "SYN %hu:%hhu -> port %hhu refused by the socket layer, ignoring (the client will retry)\n",
             fromAddr, (uint8_t) seg->srcPort, (uint8_t) seg->destPort);
         return;
      }
      initConn(id);

      c = &conns[id];
      c->localPort  = seg->destPort;
      c->remoteAddr = fromAddr;
      c->remotePort = seg->srcPort;
      c->rcvNxt     = seg->seq + 1; // their SYN used one number
      c->rcvRead = c->rcvNxt;
      c->peerWindow = seg->window;
      c->sndUna     = TCP_ISN_SERVER; // our SYN uses this number
      c->sndNxt     = TCP_ISN_SERVER + 1;
      c->sndEnd     = c->sndNxt;

      setState(id, TCP_SYN_RCVD);
      sendSegment(id, TCP_FLAG_SYN | TCP_FLAG_ACK, TCP_ISN_SERVER, NULL, 0);
      startTimer(id);
   }

   void handleSegment(uint8_t id, tcpSegment* seg){
      tcpConn* c;

      c = &conns[id];

      // handshake

      // client: waiting for a SYN-ACK that acknowledges our SYN
      if(c->state == TCP_SYN_SENT){
         if((seg->flags & TCP_FLAG_SYN) && (seg->flags & TCP_FLAG_ACK)
            && seg->ack == c->sndUna + 1){
            c->rcvNxt     = seg->seq + 1; // their SYN used one number
            c->rcvRead    = c->rcvNxt;
            c->sndUna     = seg->ack; // our SYN is acknowledged
            c->peerWindow = seg->window;
            stopTimer(id);
            setState(id, TCP_ESTABLISHED);
            sendSegment(id, TCP_FLAG_ACK, c->sndNxt, NULL, 0);
            signal TCP.connectDone(id, SUCCESS);
         } else{
            dbg(TRANSPORT_CHANNEL, "conn=%hhu unexpected segment in SYN_SENT, ignoring\n", id);
         }
         return;
      }

      // server: waiting for the final handshake ACK
      if(c->state == TCP_SYN_RCVD){
         if(seg->flags == TCP_FLAG_SYN){
            // a retransmitted SYN matched THIS record by its tuple: repeat the
            // answer, never allocate a second record for the same attempt
            dbg(TRANSPORT_CHANNEL, "conn=%hhu duplicate SYN, resending SYN+ACK\n", id);
            sendSegment(id, TCP_FLAG_SYN | TCP_FLAG_ACK, c->sndUna, NULL, 0);
            return;
         }
         // the final ACK, or (if that ACK was lost) a data segment carrying the same ack number
         if(!(seg->flags & TCP_FLAG_SYN) && (seg->flags & (TCP_FLAG_ACK | TCP_FLAG_DATA))
            && seg->ack == c->sndUna + 1){
            c->sndUna     = seg->ack;
            c->peerWindow = seg->window;
            stopTimer(id);
            setState(id, TCP_ESTABLISHED);
            // only this SYN_RCVD -> ESTABLISHED transition reports a completed connection,
            // so a repeated final ACK can never make it "ready to accept" twice
            signal TCP.established(id);
            if(!(seg->flags & TCP_FLAG_DATA)){
               return;
            }
            // data that completed the handshake: fall through and keep it
         } else{
            return;
         }
      }

      // after the handshake

      // a repeated SYN-ACK means our final handshake ACK was lost
      if((seg->flags & TCP_FLAG_SYN) && (seg->flags & TCP_FLAG_ACK)){
         dbg(TRANSPORT_CHANNEL, "conn=%hhu duplicate SYN+ACK, resending ACK\n", id);
         sendSegment(id, TCP_FLAG_ACK, c->sndNxt, NULL, 0);
         return;
      }

      handleAck(id, seg);

      if(seg->flags & TCP_FLAG_DATA){
         handleData(id, seg);
      }

      switch(c->state){
         case TCP_ESTABLISHED:
            if((seg->flags & TCP_FLAG_FIN) && acceptFin(id, seg)){
               // the other side is done sending. Project 4: we do NOT close by
               // ourselves any more. The app reads the buffered bytes, then read()
               // reports EOF, then the app calls close() (-> LAST_ACK).
               dbg(TRANSPORT_CHANNEL, "conn=%hhu peer closed its direction, %hhu unread bytes before EOF\n",
                   id, c->rcvCount);
               setState(id, TCP_CLOSE_WAIT);
            }
            break;

         case TCP_FIN_WAIT_1:
            if(c->sndUna == c->finSeq + 1) { // our FIN was ACKed
               setState(id, TCP_FIN_WAIT_2);
               stopTimer(id);
               startTimer(id); // bounded wait for their FIN
            }
            if((seg->flags & TCP_FLAG_FIN) && c->state == TCP_FIN_WAIT_2 && acceptFin(id, seg)) {
               enterTimeWait(id);
            }
            break;

         case TCP_FIN_WAIT_2:
            if((seg->flags & TCP_FLAG_FIN) && acceptFin(id, seg)) {
               enterTimeWait(id);
            }
            break;

         case TCP_LAST_ACK:
            if(c->sndUna == c->finSeq + 1) { // the final ACK
               finishClose(id);
               return;
            }
            if(seg->flags & TCP_FLAG_FIN) {
               acceptFin(id, seg); // repeated FIN: re-ACK it
            }
            break;

         case TCP_CLOSE_WAIT:
         case TCP_TIME_WAIT:
            if(seg->flags & TCP_FLAG_FIN) {
               acceptFin(id, seg);  // repeated FIN: re-ACK it
            }
            break;
      }

      trySend(id);
   }

   // what happens when a connection's timer runs out
   void onTimeout(uint8_t id){
      tcpConn* c;
      uint8_t probe[1];

      c = &conns[id];

      // the end of TIME_WAIT is the normal end of a close, not a failure
      if(c->state == TCP_TIME_WAIT){
         if(c->rcvCount > 0){
            // unread incoming data stays available until the app consumes it
            dbg(TRANSPORT_CHANNEL, "conn=%hhu TIME_WAIT over but %hhu unread bytes remain, keeping the record\n",
                id, c->rcvCount);
            c->deadline = call tickTimer.getNow() + TCP_TIME_WAIT_MS;
            return;
         }
         finishClose(id);
         return;
      }

      c->retries++;
      if(c->retries > TCP_MAX_RETRIES){
         dbg(TRANSPORT_CHANNEL, "conn=%hhu no answer after %d retries, giving up\n", id, TCP_MAX_RETRIES);
         failConn(id);
         return;
      }

      dbg(TRANSPORT_CHANNEL, "conn=%hhu TIMEOUT #%hhu in %s\n", id, c->retries, stateName(c->state));

      switch(c->state){
         case TCP_SYN_SENT:
            sendSegment(id, TCP_FLAG_SYN, c->sndUna, NULL, 0);
            break;
         case TCP_SYN_RCVD:
            sendSegment(id, TCP_FLAG_SYN | TCP_FLAG_ACK, c->sndUna, NULL, 0);
            break;
         case TCP_ESTABLISHED:
         case TCP_CLOSE_WAIT:
            if(c->peerWindow == 0 && c->sndEnd != c->sndUna){
               // ZERO WINDOW: send 1 byte. The receiver keeps it if it has room now,
               // and either way answers with its current window.
               c->sndNxt = c->sndUna;
               probe[0] = c->sendBuf[c->sndNxt % TCP_BUFFER_SIZE];
               dbg(TRANSPORT_CHANNEL, "conn=%hhu ZERO WINDOW: sending 1-byte probe seq=%hu\n", id, c->sndNxt);
               sendSegment(id, TCP_FLAG_DATA, c->sndNxt, probe, 1);
               c->sndNxt += 1;
            } else if(c->sndNxt != c->sndUna) {
               if(USE_CONGESTION_CONTROL){
                  cutWindow(id, TRUE);        // timeout = severe congestion signal
                  c->recover = c->sndNxt;
               }
               dbg(TRANSPORT_CHANNEL, "conn=%hhu resending from seq %hu\n", id, c->sndUna);
               c->sndNxt = c->sndUna; // go back to the oldest unACKed byte
               trySend(id);
            }
            break;
         case TCP_FIN_WAIT_1:
         case TCP_LAST_ACK:
            sendSegment(id, TCP_FLAG_FIN, c->finSeq, NULL, 0);
            break;
         default:
            break; // FIN_WAIT_2: nothing to resend, just a bounded wait
      }
      startTimer(id);
   }

   // receiving a packet from IP layer
   event void IP.receive(pack* msg){
      tcpSegment* seg;
      int8_t id;
      char fl[20];

      if(msg->protocol != PROTOCOL_TCP){
         return;   // ping and others belong to Node
      }

      seg = (tcpSegment*) msg->payload;

      // check the length BEFORE touching the data (spec: validate before access)
      if(seg->len > TCP_MAX_DATA){
         dbg(TRANSPORT_CHANNEL, "Malformed segment from %hu (len %hhu), dropping\n", msg->src, (uint8_t) seg->len);
         return;
      }

      flagStr(seg->flags, fl);
      dbg(TCP_DETAIL_CHANNEL, "RX %s from %hu:%hhu to port %hhu seq=%hu ack=%hu len=%hhu wnd=%hhu\n",
         fl, msg->src, (uint8_t) seg->srcPort, (uint8_t) seg->destPort,
         (uint16_t) seg->seq, (uint16_t) seg->ack, (uint8_t) seg->len, (uint8_t) seg->window);

      // 1) an existing connection, matched by the FULL tuple (our port, their
      //    address, their port). Several accepted connections share our port.
      id = findExact(seg->destPort, msg->src, seg->srcPort);
      if(id >= 0){
         handleSegment(id, seg);
         return;
      }

      // 2) no connection yet: only a SYN can start one (the socket layer decides)
      if(seg->flags == TCP_FLAG_SYN){
         acceptSyn(msg->src, seg);
         return;
      }

      dbg(TRANSPORT_CHANNEL, "No connection for this segment, ignoring\n");
   }

   event void Boot.booted(){
      call tickTimer.startPeriodic(TCP_TICK_MS);
   }

   // every 250 ms, any connection whose deadline has passed gets onTimeout
   event void tickTimer.fired(){
      uint8_t i;
      uint32_t now;

      now = call tickTimer.getNow();
      for(i = 0; i < MAX_CONNECTIONS; i++){
         if(conns[i].state == TCP_CLOSED || conns[i].state == TCP_LISTEN){
            continue; // free records and listeners have no timer
         }
         if(conns[i].deadline != 0 && now >= conns[i].deadline){
            onTimeout(i);
         }
      }
   }

   command int8_t TCP.connect(uint8_t srcPort, uint16_t destAddr, uint8_t destPort){
      int8_t id;
      tcpConn* c;

      if(findExact(srcPort, destAddr, destPort) >= 0){
         dbg(TRANSPORT_CHANNEL, "Connection %hhu->%hu:%hhu already exists\n", srcPort, destAddr, destPort);
         return -1;
      }
      id = allocConn();
      if(id < 0){
         return -1;
      }

      c = &conns[id];
      c->localPort  = srcPort;
      c->remoteAddr = destAddr;
      c->remotePort = destPort;
      c->sndUna = TCP_ISN_CLIENT; // our SYN uses this number
      c->sndNxt = TCP_ISN_CLIENT + 1; // the first data byte comes after the SYN
      c->sndEnd = c->sndNxt; // nothing queued yet

      setState(id, TCP_SYN_SENT);
      sendSegment(id, TCP_FLAG_SYN, TCP_ISN_CLIENT, NULL, 0);
      startTimer(id);

      return id;
   }

   // queue bytes to send. Returns how many fit (may be fewer than len).
   command uint16_t TCP.write(uint8_t id, uint8_t* buf, uint16_t len){
      tcpConn* c;
      uint16_t space;
      uint16_t n;
      uint16_t i;

      if(id >= MAX_CONNECTIONS) {
         return 0;
      }
      c = &conns[id];
      // ESTABLISHED, or CLOSE_WAIT (the peer stopped sending but still receives)
      if((c->state != TCP_ESTABLISHED && c->state != TCP_CLOSE_WAIT) || c->closeAsked) {
         return 0; // not connected yet, or closing: no new bytes
      }

      // stored bytes (sent-not-ACKed + queued) can never be more than 128
      space = TCP_BUFFER_SIZE - (uint16_t)(c->sndEnd - c->sndUna);
      n = (len < space) ? len : space;

      for(i = 0; i < n; i++){
         c->sendBuf[(c->sndEnd + i) % TCP_BUFFER_SIZE] = buf[i];
      }
      c->sndEnd += n;
      if(n > 0){
         trySend(id);
      }
      return n;
   }

   // take received bytes out of the buffer. Returns how many were read.
   command uint16_t TCP.read(uint8_t id, uint8_t* buf, uint16_t len){
      tcpConn* c;
      uint16_t n;
      uint16_t i;
      uint8_t freeBefore;

      if(id >= MAX_CONNECTIONS) {
         return 0;
      }
      c = &conns[id];
      if(c->state == TCP_CLOSED || c->state == TCP_LISTEN) {
         return 0;
      }

      n = (len < c->rcvCount) ? len : c->rcvCount;
      freeBefore = freeRecvSpace(id);
      for(i = 0; i < n; i++) {
         buf[i] = c->rcvBuf[(c->rcvRead + i) % TCP_BUFFER_SIZE];
      }
      c->rcvRead  += n;
      c->rcvCount -= n;

      // if our window was too small for the sender, tell it about the new space
      // (only in states where the peer may still send us data)
      if(n > 0 && freeBefore < TCP_MAX_DATA
         && (c->state == TCP_ESTABLISHED || c->state == TCP_FIN_WAIT_1 || c->state == TCP_FIN_WAIT_2)) {
         dbg(TRANSPORT_CHANNEL, "conn=%hhu window reopened to %hhu, sending update\n", id, freeRecvSpace(id));
         sendSegment(id, TCP_FLAG_ACK, c->sndNxt, NULL, 0);
      }
      if(n > 0){
         trySend(id);   // server in CLOSE_WAIT: once everything is read, send our FIN
      }
      return n;
   }

   // graceful close: no new bytes, send what's queued, then FIN
   command error_t TCP.close(uint8_t id){
      if(id >= MAX_CONNECTIONS){
         return FAIL;
      }
      if(conns[id].state != TCP_ESTABLISHED && conns[id].state != TCP_CLOSE_WAIT){
         return FAIL;
      }
      dbg(TRANSPORT_CHANNEL, "conn=%hhu close requested: FIN after queued data is ACKed\n", id);
      conns[id].closeAsked = TRUE;
      trySend(id); // sends the FIN right away if nothing is left
      return SUCCESS;
   }

   command int8_t TCP.findConn(uint8_t localPort, uint16_t remoteAddr, uint8_t remotePort){
      return findExact(localPort, remoteAddr, remotePort);
   }

   // drop a record now, without a FIN (listener shutdown / hard release)
   command void TCP.abort(uint8_t id){
      if(id >= MAX_CONNECTIONS || conns[id].state == TCP_CLOSED){
         return;
      }
      dbg(TRANSPORT_CHANNEL, "conn=%hhu aborted in %s by the socket layer, record released\n",
          id, stateName(conns[id].state));
      setState(id, TCP_CLOSED);
      conns[id].deadline = 0;
   }

   command bool TCP.peerClosed(uint8_t id){
      if(id >= MAX_CONNECTIONS || conns[id].state == TCP_CLOSED){
         return FALSE;
      }
      return conns[id].finRcvd;
   }

   command uint8_t TCP.getState(uint8_t id){
      if(id >= MAX_CONNECTIONS){
         return TCP_CLOSED;
      }
      return conns[id].state;
   }

   command uint8_t TCP.rcvQueued(uint8_t id){
      if(id >= MAX_CONNECTIONS){
         return 0;
      }
      return conns[id].rcvCount;
   }

   command uint8_t TCP.sndQueued(uint8_t id){
      if(id >= MAX_CONNECTIONS){
         return 0;
      }
      return (uint8_t)(conns[id].sndEnd - conns[id].sndUna);
   }

   command char* TCP.stateName(uint8_t s){
      return stateName(s);
   }

}   
    


