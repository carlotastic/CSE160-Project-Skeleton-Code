#ifndef __CHANNELS_H__
#define __CHANNELS_H__

// These should really be const value, but the dbg command will spit out a ton
// of warnings.
char COMMAND_CHANNEL[]="command";
char GENERAL_CHANNEL[]="general";

// Project 1
char NEIGHBOR_CHANNEL[]="neighbor";
char FLOODING_CHANNEL[]="flooding";

// Project 2
char ROUTING_CHANNEL[]="routing";
char DV_ADV_CHANNEL[]="dvadv"; // logs every advertised entry (poison reverse test)

// Project 3
char TRANSPORT_CHANNEL[]="transport";
char TCP_DETAIL_CHANNEL[]="tcpdetail";
char CWND_CHANNEL[]="cwnd"; // every congestion-window change (extra credit)

// Project 4
char SOCKET_CHANNEL[]="Project4Sockets"; // socket calls: create/bind/listen/connect/accept/close/EOF/errors
char APP_CHANNEL[]="Project4App";        // echo application: printed text, byte counts, summaries

// Personal Debuggin Channels for some of the additional models implemented.
char HASHMAP_CHANNEL[]="hashmap";
#endif
