/**
 * ANDES Lab - University of California, Merced
 * This class provides the basic functions of a network node.
 *
 * @author UCM ANDES Lab
 * @date   2013/09/03
 *
 */

#include "includes/packet.h"

configuration NodeC{
}
implementation {
    components MainC;
    components Node;
    Node -> MainC.Boot;

    components CommandHandlerC;
    Node.CommandHandler -> CommandHandlerC;

    // flooding and neighbor discovery both use LinkLayerC,
    // so Node doesn't need to wire the radio (ActiveMessageC) itself.
    components FloodingC;
    Node.Flooding -> FloodingC;

    components NeighborDiscoveryC;
    Node.NeighborDiscovery -> NeighborDiscoveryC;

    components DistanceVectorC;
    Node.DistanceVector -> DistanceVectorC;

    components IPC;
    Node.IP -> IPC;

    // Project 4: the app gets sockets only. SocketC wires itself to the
    // Project 3 transport (TransportC); Node never touches TCP directly.
    components SocketC;
    Node.Transport -> SocketC;

    components new TimerMilliC() as appTimer;
    Node.appTimer -> appTimer;
}
