interface CommandHandler{
   // Events
   event void ping(uint16_t destination, uint8_t *payload);
   event void pingTTL(uint16_t destination, uint8_t ttl, uint8_t *payload);
   event void printNeighbors();
   event void printRouteTable();
   event void printLinkState();
   event void printDistanceVector();
   event void setDropRule(uint16_t src, uint8_t flags, uint16_t value, uint8_t count);

   // Project 4 stream-socket echo application (test driver commands)
   event void streamServer(uint8_t port, uint8_t readChunk, uint8_t backlog);
   event void streamClient(uint8_t localPort, uint16_t serverNode, uint8_t serverPort, uint8_t *tag,
                           uint8_t writeChunk, uint8_t readChunk, uint16_t msgLen, uint8_t flags);
   event void streamStart(uint8_t localPort);
   event void streamSend(uint8_t localPort, uint8_t *tag, uint16_t msgLen);
   event void streamClose(uint8_t localPort);
   // pause/resume app reads on ONE socket, named by its tuple (remoteNode 0 = the listener's accepts)
   event void pauseConsumer(uint8_t localPort, uint16_t remoteNode, uint8_t remotePort);
   event void resumeConsumer(uint8_t localPort, uint16_t remoteNode, uint8_t remotePort);
   event void socketTest();
   event void socketDump();
   event void streamStop(uint8_t port);   // close the listener on port

   event void setAppServer();
   event void setAppClient();
}
