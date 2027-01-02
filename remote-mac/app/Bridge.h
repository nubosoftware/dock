#include "../build/rd_core.h"
#include "../third_party/libdatachannel/include/rtc/rtc.h"
// Same values as core/wire.blood.
enum { MSG_CONFIG = 1, MSG_FRAME = 2, MSG_ACK = 3, MSG_EVENT = 4, MSG_KEY_REQUEST = 5, MSG_POINTER = 6, MSG_SHAPE = 7, MSG_PING = 9, MSG_BYE = 10, MSG_CLIP = 11, MSG_CLIP_ACK = 12, MSG_FILE_GET = 13, MSG_FILE_PART = 14, MSG_DRAG = 15, MSG_FINGERPRINT = 16, MSG_COVER = 17, MSG_UNLOCK = 18, MSG_SCREEN = 19 };
enum { BYE_STOPPED = 1, BYE_REPLACED = 2, BYE_REMOVED = 3, BYE_DISCONNECTED = 4, BYE_CAPTURE = 5 };
// What `rd_order_next` says, the same as in core/order.blood.
enum { ORDER_DECODE = 1, ORDER_DROP = 2, ORDER_ACK = 3, ORDER_ASK = 4 };
// What `rd_race_next` says, and why it ended, the same as in core/race.blood.
enum { RACE_BEGIN = 1, RACE_VIEW = 2, RACE_CONNECT = 3, RACE_OFFER = 4, RACE_JOIN = 5, RACE_CLOSE = 6, RACE_DROP_UDP = 7, RACE_WON = 8, RACE_LOST = 9, RACE_END = 10, RACE_ASK = 11, RACE_DROP_RELAY = 12 };
enum { WHY_USER = 0, WHY_VIEWER = 1, WHY_RELAY = 2 };
// What `rd_fetch_next` and `rd_fetch_part` say, and the states of a copy, the same as in core/files.blood.
enum { FETCH_ASK = 1, FETCH_FOLDER = 2, FETCH_EMPTY = 3, FETCH_SKIP = 4, FETCH_END = 5 };
enum { PART_BAD = 0, PART_WRITE = 1, PART_LOST = 2, PART_IGNORE = 3 };
enum { FETCH_PROMISED = 0, FETCH_RUNNING = 1, FETCH_ENDING = 2, FETCH_DONE = 3, FETCH_FAILED = 4 };
// What `rd_copied` found, the same as in core/clip.blood.
enum { COPIED_CONTENTS = 1, COPIED_FILES = 2, COPIED_DROP = 3, COPIED_DRAG = 4 };
// What `rd_desk_next` and `rd_desk_input` say, and how unlocking ended, the same as in core/desk.blood.
enum { DESK_TELL = 1, DESK_COVER = 2, DESK_UNCOVER = 3, DESK_SCREEN = 4, DESK_NO_SCREEN = 5, DESK_CAPTURE = 6, DESK_CLOSE = 7, DESK_RELEASE = 8 };
enum { INPUT_PLAY = 1, INPUT_KEEP = 2, INPUT_PRESSED = 4, INPUT_LOOK = 8 };
enum { UNLOCK_OPEN = 0, UNLOCK_WRONG = 1, UNLOCK_UNTYPED = 2 };
// Flags of COVER.
enum { COVER_OFF = 0, COVER_ON = 1, COVER_LEAVE = 2 };
enum { IN_MOVE = 1, IN_BUTTON_DOWN = 2, IN_BUTTON_UP = 3, IN_KEY_DOWN = 4, IN_KEY_UP = 5, IN_SCROLL = 6 };

// Virtual screens. Apple does not document these classes, so they are looked up by name: a macOS without them only loses this feature.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
@protocol RDVirtualDescriptor
@property (strong) dispatch_queue_t queue;
@property (strong) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters;
@property (copy) void (^terminationHandler)(id, id);
@end
@protocol RDVirtualMode
- (id)initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:(double)r;
@end
@protocol RDVirtualSettings
@property (strong) NSArray *modes;
@property unsigned int hiDPI;
@end
@protocol RDVirtualDisplay
- (id)initWithDescriptor:(id)d;
- (BOOL)applySettings:(id)s;
@property (readonly) unsigned int displayID;
@end

static inline BOOL rd_virtual_can(void) {
    Class d = NSClassFromString(@"CGVirtualDisplay"), e = NSClassFromString(@"CGVirtualDisplayDescriptor"), s = NSClassFromString(@"CGVirtualDisplaySettings"), m = NSClassFromString(@"CGVirtualDisplayMode");
    return [d instancesRespondToSelector:@selector(initWithDescriptor:)] && [d instancesRespondToSelector:@selector(applySettings:)] && [d instancesRespondToSelector:@selector(displayID)]
        && [e instancesRespondToSelector:@selector(setMaxPixelsWide:)] && [e instancesRespondToSelector:@selector(setTerminationHandler:)] && [e instancesRespondToSelector:@selector(setSerialNum:)]
        && [s instancesRespondToSelector:@selector(setModes:)] && [s instancesRespondToSelector:@selector(setHiDPI:)]
        && [m instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)];
}
/// The screen is there for as long as the object. Its size comes with `rd_virtual_size`.
static inline id _Nullable rd_virtual_make(NSString *_Nonnull name, unsigned int maxWide, unsigned int maxHigh, void (^_Nonnull ended)(void)) {
    if (!rd_virtual_can()) return nil;
    id<RDVirtualDescriptor> d = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    d.queue = dispatch_get_main_queue();
    d.name = name;
    d.maxPixelsWide = maxWide; d.maxPixelsHigh = maxHigh;
    d.sizeInMillimeters = CGSizeMake(600, 340);
    d.vendorID = 0x4e42; d.productID = 1; d.serialNum = 1;
    d.terminationHandler = ^(id a, id b) { ended(); };
    return [(id<RDVirtualDisplay>)[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
}
static inline BOOL rd_virtual_size(id _Nonnull display, unsigned int w, unsigned int h, BOOL retina) {
    id<RDVirtualSettings> s = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    s.hiDPI = retina ? 1 : 0;
    id m = [(id<RDVirtualMode>)[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:w height:h refreshRate:60];
    if (!m) return NO;
    s.modes = @[m];
    return [(id<RDVirtualDisplay>)display applySettings:s];
}
static inline CGDirectDisplayID rd_virtual_id(id _Nonnull display) { return [(id<RDVirtualDisplay>)display displayID]; }
