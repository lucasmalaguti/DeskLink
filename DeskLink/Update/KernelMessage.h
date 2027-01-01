#ifndef KERNEL_MESSAGE_H
#define KERNEL_MESSAGE_H
#include <bsm/libbsm.h>
#include <mach/mach.h>
#include <stdbool.h>

// Messages between two processes of this user, each with the sender's identity written by
// the kernel. A pipe or a file could have been filled by any program.

#define KERNEL_MESSAGE_CAPACITY 16384

/// A new port. With a name, processes of this login can find it; the name must be new.
mach_port_t KernelPortCreate(const char *name);
mach_port_t KernelPortFind(const char *name);
void KernelPortClose(mach_port_t port);
/// `answers` receives the one answer this message allows.
bool KernelMessageSend(mach_port_t port, mach_port_t answers);
bool KernelMessageAnswer(mach_port_t answer, const void *bytes, uint32_t length);
/// The number of bytes, -1 after `milliseconds`, or -2 for a message which was not ours. `answer` is set if the sender waits for one.
int KernelMessageReceive(mach_port_t port, void *bytes, uint32_t milliseconds, audit_token_t *sender, mach_port_t *answer);

/// While false, Keychain refuses at once what it would ask the user about. Returns what it was.
bool KeychainMayAsk(bool allowed);
#endif
