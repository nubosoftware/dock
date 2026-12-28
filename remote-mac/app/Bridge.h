#include "../build/rd_core.h"
// Same values as core/wire.blood.
enum { MSG_CONFIG = 1, MSG_FRAME = 2, MSG_ACK = 3, MSG_EVENT = 4, MSG_KEY_REQUEST = 5, MSG_POINTER = 6, MSG_SHAPE = 7, MSG_PAIR = 8, MSG_PING = 9, MSG_BYE = 10, MSG_CLIP = 11, MSG_CLIP_ACK = 12 };
enum { BYE_STOPPED = 1, BYE_REPLACED = 2, BYE_REMOVED = 3, BYE_DISCONNECTED = 4, BYE_CAPTURE = 5 };
enum { IN_MOVE = 1, IN_BUTTON_DOWN = 2, IN_BUTTON_UP = 3, IN_KEY_DOWN = 4, IN_KEY_UP = 5, IN_SCROLL = 6 };
