#include "KernelMessage.h"
#include <Security/Security.h>
#include <servers/bootstrap.h>
#include <string.h>

typedef struct {
    mach_msg_header_t header;
    uint32_t length;
    uint8_t bytes[KERNEL_MESSAGE_CAPACITY];
} Message;

// Both are deprecated in favor of launchd services, which would stay installed.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static bool announce(const char *name, mach_port_t port) {
    return bootstrap_register(bootstrap_port, (char *)name, port) == KERN_SUCCESS;
}
bool KeychainMayAsk(bool allowed) {
    Boolean before = true;
    SecKeychainGetUserInteractionAllowed(&before);
    SecKeychainSetUserInteractionAllowed(allowed);
    return before;
}
#pragma clang diagnostic pop

mach_port_t KernelPortCreate(const char *name) {
    mach_port_t port = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port) != KERN_SUCCESS) return MACH_PORT_NULL;
    if (mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND) == KERN_SUCCESS
        && (!name || announce(name, port))) return port;
    KernelPortClose(port);
    return MACH_PORT_NULL;
}

mach_port_t KernelPortFind(const char *name) {
    mach_port_t port = MACH_PORT_NULL;
    return bootstrap_look_up(bootstrap_port, name, &port) == KERN_SUCCESS ? port : MACH_PORT_NULL;
}

void KernelPortClose(mach_port_t port) {
    if (port != MACH_PORT_NULL) mach_port_destruct(mach_task_self(), port, -1, 0);
}

static bool deliver(mach_port_t to, mach_msg_bits_t kind, mach_port_t answers, const void *bytes, uint32_t length) {
    Message message = {0};
    if (length > sizeof message.bytes) return false;
    message.header.msgh_bits = MACH_MSGH_BITS(kind, answers ? MACH_MSG_TYPE_MAKE_SEND_ONCE : 0);
    message.header.msgh_size = sizeof message;
    message.header.msgh_remote_port = to;
    message.header.msgh_local_port = answers;
    message.length = length;
    if (length) memcpy(message.bytes, bytes, length);
    kern_return_t result = mach_msg(&message.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof message, 0,
                                    MACH_PORT_NULL, 5000, MACH_PORT_NULL);
    memset_s(&message, sizeof message, 0, sizeof message);
    return result == MACH_MSG_SUCCESS;
}

bool KernelMessageSend(mach_port_t port, mach_port_t answers) {
    return deliver(port, MACH_MSG_TYPE_COPY_SEND, answers, NULL, 0);
}

bool KernelMessageAnswer(mach_port_t answer, const void *bytes, uint32_t length) {
    return deliver(answer, MACH_MSG_TYPE_MOVE_SEND_ONCE, MACH_PORT_NULL, bytes, length);
}

int KernelMessageReceive(mach_port_t port, void *bytes, uint32_t milliseconds, audit_token_t *sender, mach_port_t *answer) {
    struct { Message message; mach_msg_max_trailer_t space; } received = {0};
    mach_msg_header_t *header = &received.message.header;
    *answer = MACH_PORT_NULL;
    if (mach_msg(header, MACH_RCV_MSG | MACH_RCV_TIMEOUT | MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0)
                 | MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT), 0, sizeof received, port, milliseconds,
                 MACH_PORT_NULL) != MACH_MSG_SUCCESS) return -1;
    if (header->msgh_size != sizeof(Message) || (header->msgh_bits & MACH_MSGH_BITS_COMPLEX)
        || received.message.length > sizeof received.message.bytes) {
        mach_msg_destroy(header); // Rights or memory which nobody here asked for.
        return -2;
    }
    *sender = ((mach_msg_audit_trailer_t *)((uint8_t *)&received + round_msg(header->msgh_size)))->msgh_audit;
    *answer = header->msgh_remote_port;
    int length = (int)received.message.length;
    memcpy(bytes, received.message.bytes, received.message.length);
    memset_s(&received, sizeof received, 0, sizeof received);
    return length;
}
