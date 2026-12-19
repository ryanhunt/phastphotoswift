#include <winsock2.h>
#include <ws2tcpip.h>
#include "CStartSockets.h"

// One scanner, one foreground receiver. All sockets are released on process exit.
static SOCKET events, listener, replies, client = INVALID_SOCKET;
static struct sockaddr_in peer;

// Owned by the single acquisition task, independent of the button connection.
static SOCKET scan = INVALID_SOCKET;

void scan_disconnect(void) {
    if (scan != INVALID_SOCKET) closesocket(scan);
    scan = INVALID_SOCKET;
}

int scan_connect(void) {
    struct sockaddr_in dest = peer;
    dest.sin_port = htons(1865);
    DWORD timeout = 15000;
    BOOL yes = TRUE;
    scan = socket(AF_INET, SOCK_STREAM, 0);
    if (scan == INVALID_SOCKET ||
        setsockopt(scan, SOL_SOCKET, SO_RCVTIMEO, (char *)&timeout, sizeof timeout) ||
        setsockopt(scan, SOL_SOCKET, SO_SNDTIMEO, (char *)&timeout, sizeof timeout) ||
        setsockopt(scan, IPPROTO_TCP, TCP_NODELAY, (char *)&yes, sizeof yes) ||
        connect(scan, (SOCKADDR *)&dest, sizeof dest)) {
        int error = WSAGetLastError();
        scan_disconnect();
        return error;
    }
    return 0;
}

int scan_receive(unsigned char *buffer, int size) {
    return recv(scan, (char *)buffer, size, 0);
}

int scan_write(const unsigned char *buffer, int size) {
    return send(scan, (const char *)buffer, size, 0);
}

static SOCKET bound(struct sockaddr_in address, int type) {
    SOCKET s = socket(AF_INET, type, 0);
    DWORD timeout = 2000;
    if (s == INVALID_SOCKET ||
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (char *)&timeout, sizeof timeout) ||
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, (char *)&timeout, sizeof timeout) ||
        bind(s, (SOCKADDR *)&address, sizeof address)) return INVALID_SOCKET;
    return s;
}

int start_open(const char *local, const char *scanner) {
    WSADATA data;
    int error = WSAStartup(MAKEWORD(2,2), &data);
    if (error) return error;
    struct sockaddr_in addr = {0};
    addr.sin_family = peer.sin_family = AF_INET;
    if (inet_pton(AF_INET, local, &addr.sin_addr) != 1 ||
        inet_pton(AF_INET, scanner, &peer.sin_addr) != 1) return WSAEINVAL;
    peer.sin_port = htons(2968);
    replies = bound(addr, SOCK_DGRAM);
    if (replies == INVALID_SOCKET) return WSAGetLastError();
    addr.sin_port = peer.sin_port;
    listener = bound(addr, SOCK_STREAM);
    if (listener == INVALID_SOCKET || listen(listener, 4)) return WSAGetLastError();
    struct ip_mreq membership;
    membership.imr_interface = addr.sin_addr;
    inet_pton(AF_INET, "239.255.255.253", &membership.imr_multiaddr);
    addr.sin_addr.s_addr = INADDR_ANY;
    events = bound(addr, SOCK_DGRAM);
    if (events == INVALID_SOCKET ||
        setsockopt(events, IPPROTO_IP, IP_ADD_MEMBERSHIP, (char *)&membership, sizeof membership))
        return WSAGetLastError();
    return 0;
}

int start_exchange(const unsigned char *request, int size, unsigned char *reply, int capacity) {
    struct sockaddr_in dest = peer;
    dest.sin_port = htons(161);
    SOCKET s = socket(AF_INET, SOCK_DGRAM, 0);
    DWORD timeout = 3000;
    int n = -1;
    if (!setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (char *)&timeout, sizeof timeout) &&
        !connect(s, (SOCKADDR *)&dest, sizeof dest) && send(s, (char *)request, size, 0) == size)
        n = recv(s, (char *)reply, capacity, 0);
    closesocket(s);
    return n;
}

void start_finish(void) {
    if (client != INVALID_SOCKET) closesocket(client);
    client = INVALID_SOCKET;
}

int start_poll(int milliseconds) {
    WSAPOLLFD fds[] = {{events, POLLRDNORM, 0}, {listener, POLLRDNORM, 0}};
    int n = WSAPoll(fds, 2, milliseconds);
    if (n <= 0) return n;
    if (fds[0].revents & POLLRDNORM) return 1;
    if (!(fds[1].revents & POLLRDNORM)) return -1;
    struct sockaddr_in source;
    int len = sizeof source;
    client = accept(listener, (SOCKADDR *)&source, &len);
    if (client == INVALID_SOCKET) return -1;
    if (source.sin_addr.s_addr == peer.sin_addr.s_addr) return 2;
    start_finish();
    return 0;
}

int start_read(int channel, unsigned char *buffer, int capacity) {
    if (channel == 2) return recv(client, (char *)buffer, capacity, 0);
    struct sockaddr_in source;
    int len = sizeof source;
    int n = recvfrom(events, (char *)buffer, capacity, 0, (SOCKADDR *)&source, &len);
    if (n <= 0 || source.sin_addr.s_addr != peer.sin_addr.s_addr || source.sin_port != peer.sin_port)
        return 0;
    return n;
}

int start_send(int channel, const unsigned char *buffer, int size) {
    if (channel == 1) return sendto(replies, (char *)buffer, size, 0, (SOCKADDR *)&peer, sizeof peer);
    int sent = 0;
    while (sent < size) {
        int n = send(client, (char *)buffer + sent, size - sent, 0);
        if (n <= 0) return -1;
        sent += n;
    }
    return sent;
}
