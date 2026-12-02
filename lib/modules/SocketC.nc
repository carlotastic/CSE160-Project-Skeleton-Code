#include "../../includes/socket.h"

// Wiring for the Project 4 socket layer: applications use Transport (sockets),
// the socket layer uses TCP (the Project 3 transport protocol).
configuration SocketC{
   provides interface Transport;
}

implementation{
   components SocketP;
   Transport = SocketP.Transport;

   components TransportC;
   SocketP.TCP -> TransportC.TCP;
}
