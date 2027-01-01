#ifndef LOOKUP_C_GATE_H
#define LOOKUP_C_GATE_H

#include "platform.h"

// The driver creates one gate per connection before starting its owner
// and frees it after the scope has joined that owner.
typedef struct LookupGate LookupGate;
LookupGate *lookup_gate_new(FlSocket wake);
void lookup_gate_free(LookupGate *gate);

#endif
