/*
 * Author: UCM ANDES Lab
 * $author$
 * $LastChangedDate: 2014-06-16 13:16:24 -0700 (Mon, 16 Jun 2014) $
 * Description: Processes commands and returns an Command ID Number.
 */

#ifndef COMMAND_H
#define COMMAND_H
 
//Command ID Number
enum{
	CMD_PING = 0,
	CMD_NEIGHBOR_DUMP=1,
	CMD_LINKSTATE_DUMP=2,
	CMD_ROUTETABLE_DUMP=3,
	CMD_TEST_CLIENT=4,   // Project 3 only (retired: the app must now use sockets)
	CMD_TEST_SERVER=5,   // Project 3 only (retired)
	CMD_KILL=6,
	CMD_TTL_PING=7,
	CMD_CLIENT_CLOSE=8,  // Project 3 only (retired)
	CMD_ERROR=9,
	CMD_DROP_RULE=10,
	CMD_PAUSE=11,        // Project 4: [localPort, remoteNode, remotePort] pause reads on one socket
	CMD_RESUME=12,       // Project 4: same payload, resume reads
	// Project 4 stream sockets
	CMD_STREAM_SERVER=13, // [port, readChunk, backlog]
	CMD_STREAM_CLIENT=14, // [localPort, serverNode, serverPort, tag0, tag1, writeChunk, readChunk, lenHi, lenLo, flags]
	CMD_STREAM_START=15,  // [localPort]
	CMD_STREAM_SEND=16,   // [localPort, tag0, tag1, lenHi, lenLo] follow-up message on a held-open client
	CMD_STREAM_CLOSE=17,  // [localPort] close a held-open client
	CMD_SOCKET_TEST=18,   // local socket API checks
	CMD_SOCKET_DUMP=19,   // print the descriptor table
	CMD_STREAM_STOP=20    // [port] close the listener (accepted sockets keep running)
};

enum{
	CMD_LENGTH = 1,
};

#endif /* COMMAND_H */
