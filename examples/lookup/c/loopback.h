#ifndef LOOKUP_C_LOOPBACK_H
#define LOOKUP_C_LOOPBACK_H

#include "platform.h"
#include <stddef.h>
#include <stdint.h>

// Return an owned nonblocking socket or FL_NO_SOCKET with errno. Ports are in
// host order. After connect, wait for writability and check SO_ERROR.
FlSocket fl_listen(uint16_t *port);
FlSocket fl_connect(uint16_t port);
FlSocket fl_accept(FlSocket listener);

// One request and one reply per connection. Zero a separate frame for
// each direction. Set data and len before sending; leave both unchanged
// across retries. The wire prefix is a big-endian byte count (0..256).
typedef struct {
    unsigned char data[256];
    size_t len;
    uint16_t prefix;
    size_t offset; // includes prefix bytes
} FlFrame;

// 1 complete, 0 retry on readiness, -1 error (EMSGSIZE for excess length,
// EPROTO for EOF before completion). Only use received data on completion.
int fl_frame_send(FlSocket fd, FlFrame *f);
int fl_frame_recv(FlSocket fd, FlFrame *f);

#endif
