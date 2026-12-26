// The ios tool's native bridge: a JSON interface to the C and Objective-C runtime for what NativeScript's metadata
// doesn't cover (private protocols, arbitrary C functions and selectors, blocks with any signature).
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs one bridge method — "symbol", "call", "msgSend", "object", "data", "string", "kvc", "protocol",
/// "protocolMethodTypes", "alloc", "free", "readMemory", "writeMemory", "block" or "takeBlockArgs" — with its
/// parameters and returns a JSON-serialisable result, or nil with a message in `error`. NativeBridge.mm documents
/// what each method takes and returns.
FOUNDATION_EXPORT NSDictionary<NSString *, id> * _Nullable NBRun(NSString *method,
                                                               NSDictionary<NSString *, id> * _Nullable params,
                                                               NSString * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
