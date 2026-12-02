/**
 * @author UCM ANDES Lab
 * $Author: abeltran2 $
 * $LastChangedDate: 2014-08-31 16:06:26 -0700 (Sun, 31 Aug 2014) $
 *
 */


#include "../../includes/CommandMsg.h"
#include "../../includes/command.h"
#include "../../includes/channels.h"

module CommandHandlerP{
   provides interface CommandHandler;
   uses interface Receive;
   uses interface Pool<message_t>;
   uses interface Queue<message_t*>;
   uses interface Packet;
}

implementation{
    task void processCommand(){
        if(! call Queue.empty()){
            CommandMsg *msg;
            uint8_t commandID;
            uint8_t* buff;
            message_t *raw_msg;
            void *payload;

            // Pop message out of queue.
            raw_msg = call Queue.dequeue();
            payload = call Packet.getPayload(raw_msg, sizeof(CommandMsg));

            // Check to see if the packet is valid.
            if(!payload){
                call Pool.put(raw_msg);
                post processCommand();
                return;
            }
            // Change it to our type.
            msg = (CommandMsg*) payload;

            dbg(COMMAND_CHANNEL, "A Command has been Issued.\n");
            buff = (uint8_t*) msg->payload;
            commandID = msg->id;

            //Find out which command was called and call related command
            switch(commandID){
            // A ping will have the destination of the packet as the first
            // value and the string in the remainder of the payload
            case CMD_PING:
                dbg(COMMAND_CHANNEL, "Command Type: Ping\n");
                signal CommandHandler.ping(buff[0], &buff[1]);
                break;
                
             // like ping, but byte 0 = dest, byte 1 = TTL, rest = message
            case CMD_TTL_PING:
                dbg(COMMAND_CHANNEL, "Command Type: Ping with TTL\n");
                signal CommandHandler.pingTTL(buff[0], buff[1], &buff[2]);
                break;

            case CMD_NEIGHBOR_DUMP:
                dbg(COMMAND_CHANNEL, "Command Type: Neighbor Dump\n");
                signal CommandHandler.printNeighbors();
                break;

            case CMD_LINKSTATE_DUMP:
                dbg(COMMAND_CHANNEL, "Command Type: Link State Dump\n");
                signal CommandHandler.printLinkState();
                break;

            case CMD_ROUTETABLE_DUMP:
                dbg(COMMAND_CHANNEL, "Command Type: Route Table Dump\n");
                signal CommandHandler.printRouteTable();
                break;

            // Project 3's cmdTestClient / cmdTestServer / cmdClientClose drove the
            // transport directly. Project 4 requires the app to use sockets, so
            // they were replaced by the stream commands below.
            case CMD_TEST_CLIENT:
            case CMD_TEST_SERVER:
            case CMD_CLIENT_CLOSE:
                dbg(COMMAND_CHANNEL, "Project 3 test command %d retired: use the Project 4 stream commands\n", commandID);
                break;

            // TEST ONLY. buff: [src, flags, valueHigh, valueLow, count]
            case CMD_DROP_RULE:
                dbg(COMMAND_CHANNEL, "Command Type: Test Drop Rule\n");
                signal CommandHandler.setDropRule(buff[0], buff[1],
                    ((uint16_t) buff[2] << 8) | buff[3], buff[4]);
                break;

            // TEST ONLY: pause / resume app reads on one socket. buff: [localPort, remoteNode, remotePort]
            case CMD_PAUSE:
                dbg(COMMAND_CHANNEL, "Command Type: Pause Reads\n");
                signal CommandHandler.pauseConsumer(buff[0], buff[1], buff[2]);
                break;

            case CMD_RESUME:
                dbg(COMMAND_CHANNEL, "Command Type: Resume Reads\n");
                signal CommandHandler.resumeConsumer(buff[0], buff[1], buff[2]);
                break;

            // ---- Project 4 stream sockets ----
            // buff: [port, readChunk, backlog]
            case CMD_STREAM_SERVER:
                dbg(COMMAND_CHANNEL, "Command Type: Stream Server\n");
                signal CommandHandler.streamServer(buff[0], buff[1], buff[2]);
                break;

            // buff: [localPort, serverNode, serverPort, tag0, tag1, writeChunk, readChunk, lenHi, lenLo, flags]
            case CMD_STREAM_CLIENT:
                dbg(COMMAND_CHANNEL, "Command Type: Stream Client\n");
                signal CommandHandler.streamClient(buff[0], buff[1], buff[2], &buff[3], buff[5], buff[6],
                    ((uint16_t) buff[7] << 8) | buff[8], buff[9]);
                break;

            // buff: [localPort]
            case CMD_STREAM_START:
                dbg(COMMAND_CHANNEL, "Command Type: Stream Start\n");
                signal CommandHandler.streamStart(buff[0]);
                break;

            // buff: [localPort, tag0, tag1, lenHi, lenLo]
            case CMD_STREAM_SEND:
                dbg(COMMAND_CHANNEL, "Command Type: Stream Send\n");
                signal CommandHandler.streamSend(buff[0], &buff[1], ((uint16_t) buff[3] << 8) | buff[4]);
                break;

            // buff: [localPort]
            case CMD_STREAM_CLOSE:
                dbg(COMMAND_CHANNEL, "Command Type: Stream Close\n");
                signal CommandHandler.streamClose(buff[0]);
                break;

            case CMD_SOCKET_TEST:
                dbg(COMMAND_CHANNEL, "Command Type: Socket API Test\n");
                signal CommandHandler.socketTest();
                break;

            case CMD_SOCKET_DUMP:
                dbg(COMMAND_CHANNEL, "Command Type: Socket Table Dump\n");
                signal CommandHandler.socketDump();
                break;

            // buff: [port]
            case CMD_STREAM_STOP:
                dbg(COMMAND_CHANNEL, "Command Type: Stream Server Stop\n");
                signal CommandHandler.streamStop(buff[0]);
                break;

            default:
                dbg(COMMAND_CHANNEL, "CMD_ERROR: \"%d\" does not match any known commands.\n", msg->id);
                break;
            }
            call Pool.put(raw_msg);
        }

        if(! call Queue.empty()){
            post processCommand();
        }
    }
    event message_t* Receive.receive(message_t* raw_msg, void* payload, uint8_t len){
        if (! call Pool.empty()){
            call Queue.enqueue(raw_msg);
            post processCommand();
            return call Pool.get();
        }
        return raw_msg;
    }
}
