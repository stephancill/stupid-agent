// A generic bridge from the ios tool's scripts to the C and Objective-C runtime.
//
// NativeScript's metadata covers the iOS SDK's own classes and functions, but it doesn't know private frameworks'
// protocols (a Protocol * return aborts the runtime) and it can't reach arbitrary C functions or selectors. The bridge
// fills that gap: scripts call host.call("native.<method>", params) and the app runs the matching method here with
// plain C and Objective-C runtime calls. Addresses cross the boundary as "0x…" hex strings so no pointer is ever
// quantised through JSON numbers.
#import "NativeBridge.h"

#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <string>
#import <unordered_map>
#import <vector>

namespace {

/// A C function taking up to eight integer or pointer arguments and returning one. On arm64 every integer and pointer
/// argument travels in a general register, so any such function can be called through this one type; smaller return
/// types are truncated by the caller when it reads the result.
typedef uint64_t (*NBCall8)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);

pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
std::unordered_map<uintptr_t, int> gSlotByBlock;
std::unordered_map<int, uintptr_t> gBlockBySlot;
std::unordered_map<int, std::vector<uint64_t>> gBlockArgs;
std::unordered_map<int, bool> gBlockRetainsArgs;
std::unordered_map<uintptr_t, void *> gAllocations;
int gNextSlot = 0;

NSMutableArray *KeepAlive(void) {
  static NSMutableArray *objects;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ objects = [[NSMutableArray alloc] init]; });
  return objects;
}

NSString *Hex(uint64_t value) { return [NSString stringWithFormat:@"0x%llx", (unsigned long long)value]; }

NSDictionary *Fail(NSString **error, NSString *message) {
  if (error != nullptr) *error = message;
  return nil;
}

BOOL ArgumentFail(NSString **error, NSString *message) {
  if (error != nullptr) *error = message;
  return NO;
}

BOOL ReadAddress(id value, uint64_t *out) {
  if ([value isKindOfClass:NSString.class]) {
    NSString *text = value;
    if (text.length == 0) return NO;
    const char *c = text.UTF8String;
    char *end = nullptr;
    unsigned long long parsed = strtoull(c, &end, 0);
    if (end != c && *end == '\0') {
      *out = parsed;
      return YES;
    }
    return NO;
  }
  if ([value isKindOfClass:NSNumber.class]) {
    *out = [value unsignedLongLongValue];
    return YES;
  }
  return NO;
}

NSString *LoadFramework(NSString *name) {
  if (![name isKindOfClass:NSString.class] || name.length == 0) return @"The framework name is missing.";
  if ([name containsString:@"/"]) {
    if (dlopen(name.UTF8String, RTLD_NOW) != nullptr) return nil;
    return [NSString stringWithFormat:@"Couldn't load %@.", name];
  }
  for (NSString *directory in @[ @"/System/Library/Frameworks", @"/System/Library/PrivateFrameworks" ]) {
    NSString *path = [NSString stringWithFormat:@"%@/%@.framework/%@", directory, name, name];
    if (dlopen(path.UTF8String, RTLD_NOW) != nullptr) return nil;
  }
  return [NSString stringWithFormat:@"Couldn't load the %@ framework.", name];
}

void *MsgSend(void) {
  static void *address;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ address = dlsym(RTLD_DEFAULT, "objc_msgSend"); });
  return address;
}

// MARK: - Blocks

struct BlockDescriptor {
  unsigned long reserved;
  unsigned long size;
  const char *signature;
};

struct BlockLayout {
  void *isa;
  int32_t flags;
  int32_t reserved;
  void *invoke;
  BlockDescriptor *descriptor;
};

void RecordBlockArgs(void *block, int count, const uint64_t *args) {
  int slot = -1;
  bool retain = false;
  pthread_mutex_lock(&gLock);
  auto it = gSlotByBlock.find((uintptr_t)block);
  if (it != gSlotByBlock.end()) {
    slot = it->second;
    gBlockArgs[slot].assign(args, args + count);
    retain = gBlockRetainsArgs[slot];
  }
  pthread_mutex_unlock(&gLock);
  // NSXPC passes autoreleased objects (an FPSandboxingURLWrapper, its scope) that die with the callback's pool.
  if (retain) {
    for (int index = 0; index < count; index++) {
      uint64_t value = args[index];
      if (value > 0x100000000ULL && value < 0x0000800000000000ULL && (value & 7) == 0) {
        [KeepAlive() addObject:(__bridge id)(void *)(uintptr_t)value];
      }
    }
  }
}

void Invoke0(void *block) { RecordBlockArgs(block, 0, nullptr); }
void Invoke1(void *block, uint64_t a0) { uint64_t args[] = {a0}; RecordBlockArgs(block, 1, args); }
void Invoke2(void *block, uint64_t a0, uint64_t a1) { uint64_t args[] = {a0, a1}; RecordBlockArgs(block, 2, args); }
void Invoke3(void *block, uint64_t a0, uint64_t a1, uint64_t a2) {
  uint64_t args[] = {a0, a1, a2};
  RecordBlockArgs(block, 3, args);
}
void Invoke4(void *block, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) {
  uint64_t args[] = {a0, a1, a2, a3};
  RecordBlockArgs(block, 4, args);
}
void Invoke5(void *block, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) {
  uint64_t args[] = {a0, a1, a2, a3, a4};
  RecordBlockArgs(block, 5, args);
}
void Invoke6(void *block, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) {
  uint64_t args[] = {a0, a1, a2, a3, a4, a5};
  RecordBlockArgs(block, 6, args);
}

/// A void block whose arguments are recorded rather than run: the script collects them with native.takeBlockArgs.
/// Its type signature is whatever the script says, so the caller (NSXPC, for one) sees the signature its protocol
/// declares instead of a guess.
uintptr_t CreateBlock(const char *signature, int arity, bool retainArgs, NSString **error) {
  if (arity < 0 || arity > 6) {
    Fail(error, @"A block takes 0 to 6 arguments.");
    return 0;
  }
  if (signature == nullptr || signature[0] != 'v') {
    Fail(error, @"Only blocks that return void are supported; give a signature starting with v.");
    return 0;
  }
  void *isa = dlsym(RTLD_DEFAULT, "_NSConcreteGlobalBlock");
  if (isa == nullptr) isa = dlsym(RTLD_DEFAULT, "_NSConcreteMallocBlock");
  if (isa == nullptr) {
    Fail(error, @"The block runtime classes aren't visible.");
    return 0;
  }
  BlockLayout *block = (BlockLayout *)calloc(1, sizeof(BlockLayout));
  BlockDescriptor *descriptor = (BlockDescriptor *)calloc(1, sizeof(BlockDescriptor));
  descriptor->reserved = 0;
  descriptor->size = sizeof(BlockLayout);
  descriptor->signature = strdup(signature);
  block->isa = isa;
  // BLOCK_IS_GLOBAL keeps _Block_copy from touching refcounts on memory it didn't allocate.
  block->flags = (1 << 28) | (1 << 30);
  block->descriptor = descriptor;
  static void *invokes[] = {(void *)Invoke0, (void *)Invoke1, (void *)Invoke2, (void *)Invoke3,
                            (void *)Invoke4, (void *)Invoke5, (void *)Invoke6};
  block->invoke = invokes[arity];
  pthread_mutex_lock(&gLock);
  int slot = gNextSlot++;
  gSlotByBlock[(uintptr_t)block] = slot;
  gBlockBySlot[slot] = (uintptr_t)block;
  gBlockRetainsArgs[slot] = retainArgs;
  pthread_mutex_unlock(&gLock);
  // The block's memory is never freed: its address is the script's handle to it for the life of the app.
  return (uintptr_t)block;
}

// MARK: - Arguments

BOOL ArgumentValue(NSDictionary *spec, NSMutableArray *holders, uint64_t *out, NSString **error) {
  if (![spec isKindOfClass:NSDictionary.class]) {
    return ArgumentFail(error, @"Each argument is an object like {\"t\": \"ptr\", \"v\": \"0x…\"}.");
  }
  NSString *kind = spec[@"t"];
  id value = spec[@"v"];
  if ([kind isEqualToString:@"ptr"] || [kind isEqualToString:@"i64"] || [kind isEqualToString:@"u64"]) {
    if (!ReadAddress(value, out)) return ArgumentFail(error, @"ptr, i64 and u64 take a number or a 0x… string.");
    return YES;
  }
  if ([kind isEqualToString:@"i32"] || [kind isEqualToString:@"u32"]) {
    uint64_t raw = 0;
    if (!ReadAddress(value, &raw)) return ArgumentFail(error, @"i32 and u32 take a number or a 0x… string.");
    *out = (uint32_t)raw;
    return YES;
  }
  if ([kind isEqualToString:@"cstr"]) {
    NSString *text = [value isKindOfClass:NSString.class] ? value : [value description];
    NSMutableData *data = [NSMutableData dataWithData:[(text ?: @"") dataUsingEncoding:NSUTF8StringEncoding]];
    uint8_t zero = 0;
    [data appendBytes:&zero length:1];
    [holders addObject:data];
    *out = (uint64_t)(uintptr_t)data.bytes;
    return YES;
  }
  if ([kind isEqualToString:@"sel"]) {
    NSString *name = [value isKindOfClass:NSString.class] ? value : [value description];
    *out = (uint64_t)(uintptr_t)sel_registerName((name ?: @"").UTF8String);
    return YES;
  }
  if ([kind isEqualToString:@"cls"]) {
    Class klass = [value isKindOfClass:NSString.class] ? NSClassFromString(value) : Nil;
    if (klass == Nil) return ArgumentFail(error, [NSString stringWithFormat:@"There's no class %@.", value]);
    *out = (uint64_t)(uintptr_t)(__bridge void *)klass;
    return YES;
  }
  if ([kind isEqualToString:@"protocol"]) {
    NSString *name = [value isKindOfClass:NSString.class] ? value : [value description];
    Protocol *protocol = NSProtocolFromString(name);
    if (protocol == nil) return ArgumentFail(error, [NSString stringWithFormat:@"There's no protocol %@.", name]);
    *out = (uint64_t)(uintptr_t)(__bridge void *)protocol;
    return YES;
  }
  if ([kind isEqualToString:@"block"]) {
    if (![spec[@"slot"] isKindOfClass:NSNumber.class]) return ArgumentFail(error, @"A block argument takes its slot number.");
    int slot = [spec[@"slot"] intValue];
    pthread_mutex_lock(&gLock);
    auto it = gBlockBySlot.find(slot);
    uintptr_t address = it == gBlockBySlot.end() ? 0 : it->second;
    pthread_mutex_unlock(&gLock);
    if (address == 0) return ArgumentFail(error, @"No block has that slot.");
    *out = (uint64_t)address;
    return YES;
  }
  if ([kind isEqualToString:@"object"] || [kind isEqualToString:@"obj"]) {
    if (spec[@"address"] != nil) {
      if (!ReadAddress(spec[@"address"], out)) return ArgumentFail(error, @"address takes a number or a 0x… string.");
      return YES;
    }
    NSString *objectKind = spec[@"kind"] ?: @"nsstring";
    id object = nil;
    if ([objectKind isEqualToString:@"nsdata"]) {
      NSString *base64 = [spec[@"base64"] isKindOfClass:NSString.class] ? spec[@"base64"] : @"";
      object = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
      if (object == nil) return ArgumentFail(error, @"base64 isn't valid NSData.");
    } else if ([objectKind isEqualToString:@"nsmutabledata"]) {
      object = [NSMutableData dataWithLength:(NSUInteger)[spec[@"length"] unsignedLongLongValue]];
    } else if ([objectKind isEqualToString:@"nsstring"]) {
      id text = spec[@"v"];
      object = [text isKindOfClass:NSString.class] ? text : [NSString stringWithFormat:@"%@", text ?: @""];
    } else {
      return ArgumentFail(error, [NSString stringWithFormat:@"Unknown object kind %@.", objectKind]);
    }
    [holders addObject:object];
    *out = (uint64_t)(uintptr_t)(__bridge void *)object;
    return YES;
  }
  return ArgumentFail(error, [NSString stringWithFormat:@"Unknown argument type %@.", kind ?: @"(missing)"]);
}

BOOL ResolveFunction(id spec, NSString *framework, void **out, NSString **error) {
  if ([framework isKindOfClass:NSString.class] && framework.length > 0) {
    NSString *problem = LoadFramework(framework);
    if (problem != nil) {
      Fail(error, problem);
      return NO;
    }
  }
  if ([spec isKindOfClass:NSString.class] && ![spec hasPrefix:@"0x"] && ![spec hasPrefix:@"0X"]) {
    void *symbol = dlsym(RTLD_DEFAULT, [spec UTF8String]);
    if (symbol == nullptr) {
      Fail(error, [NSString stringWithFormat:@"%@ isn't a loaded symbol. Pass framework, or the function's address.", spec]);
      return NO;
    }
    *out = symbol;
    return YES;
  }
  uint64_t address = 0;
  if (!ReadAddress(spec, &address) || address == 0) {
    Fail(error, @"Give a symbol name or a 0x… function address.");
    return NO;
  }
  *out = (void *)(uintptr_t)address;
  return YES;
}

NSDictionary *ResultValue(uint64_t raw, NSString *type, NSMutableArray *holders) {
  NSString *kind = [type isKindOfClass:NSString.class] ? type : @"void";
  if ([kind isEqualToString:@"void"]) return @{@"value" : [NSNull null]};
  if ([kind isEqualToString:@"i32"]) return @{@"value" : @((int32_t)(uint32_t)raw)};
  if ([kind isEqualToString:@"u32"]) return @{@"value" : @((uint32_t)raw)};
  if ([kind isEqualToString:@"i64"]) return @{@"value" : @((long long)raw)};
  if ([kind isEqualToString:@"u64"]) return @{@"value" : @((unsigned long long)raw)};
  if ([kind isEqualToString:@"double"]) {
    double value;
    memcpy(&value, &raw, sizeof(value));
    return @{@"value" : @(value)};
  }
  if ([kind isEqualToString:@"cstr"]) {
    if (raw == 0) return @{@"value" : [NSNull null]};
    const char *text = (const char *)(uintptr_t)raw;
    return @{@"value" : [NSString stringWithUTF8String:(text ?: "")] ?: [NSNull null]};
  }
  if ([kind isEqualToString:@"ptr"]) return @{@"address" : Hex(raw)};
  if ([kind isEqualToString:@"obj"]) {
    if (raw == 0) return @{@"address" : @"0x0", @"class" : [NSNull null]};
    id object = (__bridge id)(void *)(uintptr_t)raw;
    // The script holds the object by address; keeping a reference here makes sure it outlives the call.
    [KeepAlive() addObject:object];
    return @{@"address" : Hex(raw), @"class" : NSStringFromClass(object_getClass(object))};
  }
  return @{@"address" : Hex(raw)};
}

NSDictionary *CallMethod(NSDictionary *params, NSString **error) {
  void *function = nullptr;
  if (!ResolveFunction(params[@"fn"], params[@"framework"], &function, error)) return nil;
  NSArray *arguments = [params[@"args"] isKindOfClass:NSArray.class] ? params[@"args"] : @[];
  if (arguments.count > 8) return Fail(error, @"A C call takes at most 8 arguments.");
  uint64_t values[8] = {0};
  NSMutableArray *holders = [NSMutableArray array];
  for (NSUInteger index = 0; index < arguments.count; index++) {
    if (!ArgumentValue(arguments[index], holders, &values[index], error)) return nil;
  }
  uint64_t result =
      ((NBCall8)function)(values[0], values[1], values[2], values[3], values[4], values[5], values[6], values[7]);
  return ResultValue(result, params[@"ret"], holders);
}

NSDictionary *MsgSendMethod(NSDictionary *params, NSString **error) {
  void *function = MsgSend();
  if (function == nullptr) return Fail(error, @"objc_msgSend isn't visible.");
  id target = params[@"target"];
  uint64_t targetAddress = 0;
  if ([target isKindOfClass:NSString.class] && ![target hasPrefix:@"0x"] && ![target hasPrefix:@"0X"]) {
    if ([params[@"framework"] isKindOfClass:NSString.class] && [params[@"framework"] length] > 0) {
      NSString *problem = LoadFramework(params[@"framework"]);
      if (problem != nil) return Fail(error, problem);
    }
    Class klass = NSClassFromString(target);
    if (klass == Nil) return Fail(error, [NSString stringWithFormat:@"There's no class %@.", target]);
    targetAddress = (uint64_t)(uintptr_t)(__bridge void *)klass;
  } else if (!ReadAddress(target, &targetAddress)) {
    return Fail(error, @"target is a class name or an object's 0x… address.");
  }
  id selectorValue = params[@"selector"];
  if (![selectorValue isKindOfClass:NSString.class] || [selectorValue length] == 0) {
    return Fail(error, @"selector is missing.");
  }
  SEL selector = sel_registerName([selectorValue UTF8String]);
  NSArray *arguments = [params[@"args"] isKindOfClass:NSArray.class] ? params[@"args"] : @[];
  if (arguments.count > 6) return Fail(error, @"An Objective-C message takes at most 6 arguments.");
  uint64_t values[6] = {0};
  NSMutableArray *holders = [NSMutableArray array];
  for (NSUInteger index = 0; index < arguments.count; index++) {
    if (!ArgumentValue(arguments[index], holders, &values[index], error)) return nil;
  }
  uint64_t result = ((NBCall8)function)(targetAddress, (uint64_t)(uintptr_t)selector, values[0], values[1], values[2],
                                        values[3], values[4], values[5]);
  NSString *kind = params[@"ret"] ?: @"obj";
  return ResultValue(result, kind, holders);
}

// MARK: - Objects and memory

NSDictionary *ObjectMethod(NSDictionary *params, NSString **error) {
  uint64_t address = 0;
  if (!ReadAddress(params[@"address"], &address) || address == 0) {
    return Fail(error, @"address is missing.");
  }
  id object = (__bridge id)(void *)(uintptr_t)address;
  return @{@"class" : NSStringFromClass(object_getClass(object)), @"address" : Hex(address)};
}

NSDictionary *DataMethod(NSDictionary *params, NSString **error) {
  uint64_t address = 0;
  if (!ReadAddress(params[@"address"], &address) || address == 0) return Fail(error, @"address is missing.");
  id object = (__bridge id)(void *)(uintptr_t)address;
  if (![object isKindOfClass:NSData.class]) {
    return Fail(error, [NSString stringWithFormat:@"%@ isn't NSData.", NSStringFromClass(object_getClass(object))]);
  }
  NSData *data = object;
  return @{@"base64" : [data base64EncodedStringWithOptions:0], @"length" : @(data.length)};
}

NSDictionary *StringMethod(NSDictionary *params, NSString **error) {
  uint64_t address = 0;
  if (!ReadAddress(params[@"address"], &address) || address == 0) return Fail(error, @"address is missing.");
  id object = (__bridge id)(void *)(uintptr_t)address;
  if (![object isKindOfClass:NSString.class]) {
    return Fail(error, [NSString stringWithFormat:@"%@ isn't NSString.", NSStringFromClass(object_getClass(object))]);
  }
  return @{@"value" : object};
}

NSDictionary *KvcMethod(NSDictionary *params, NSString **error) {
  uint64_t address = 0;
  if (!ReadAddress(params[@"address"], &address) || address == 0) return Fail(error, @"address is missing.");
  id object = (__bridge id)(void *)(uintptr_t)address;
  NSString *key = params[@"key"];
  if (![key isKindOfClass:NSString.class] || key.length == 0) return Fail(error, @"key is missing.");
  id value = nil;
  @try {
    value = [object valueForKey:key];
  } @catch (NSException *exception) {
    return Fail(error, [NSString stringWithFormat:@"valueForKey: %@ threw: %@", key, exception.reason ?: @"?"]);
  }
  if (value == nil) return @{@"address" : @"0x0", @"class" : [NSNull null]};
  if ([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class]) {
    return @{@"value" : value};
  }
  [KeepAlive() addObject:value];
  return @{@"address" : Hex((uint64_t)(uintptr_t)(__bridge void *)value),
           @"class" : NSStringFromClass(object_getClass(value))};
}

NSDictionary *ProtocolMethod(NSDictionary *params, NSString **error) {
  NSString *name = params[@"name"];
  if (![name isKindOfClass:NSString.class] || name.length == 0) return Fail(error, @"name is missing.");
  if ([params[@"framework"] isKindOfClass:NSString.class] && [params[@"framework"] length] > 0) {
    NSString *problem = LoadFramework(params[@"framework"]);
    if (problem != nil) return Fail(error, problem);
  }
  Protocol *protocol = NSProtocolFromString(name);
  if (protocol == nil) protocol = objc_getProtocol(name.UTF8String);
  if (protocol == nil) {
    return Fail(error, [NSString stringWithFormat:@"There's no protocol %@. Load its framework first.", name]);
  }
  return @{@"address" : Hex((uint64_t)(uintptr_t)(__bridge void *)protocol)};
}

NSDictionary *ProtocolMethodTypesMethod(NSDictionary *params, NSString **error) {
  id protocolSpec = params[@"protocol"];
  Protocol *protocol = nil;
  if ([protocolSpec isKindOfClass:NSString.class]) {
    protocol = NSProtocolFromString(protocolSpec);
    if (protocol == nil) protocol = objc_getProtocol([protocolSpec UTF8String]);
  } else {
    uint64_t address = 0;
    if (ReadAddress(protocolSpec, &address)) protocol = (__bridge Protocol *)(void *)(uintptr_t)address;
  }
  if (protocol == nil) return Fail(error, @"There's no such protocol.");
  NSString *selectorName = params[@"selector"];
  if (![selectorName isKindOfClass:NSString.class] || selectorName.length == 0) {
    return Fail(error, @"selector is missing.");
  }
  SEL selector = NSSelectorFromString(selectorName);
  struct objc_method_description description = protocol_getMethodDescription(protocol, selector, YES, YES);
  if (description.types == nullptr) {
    description = protocol_getMethodDescription(protocol, selector, NO, YES);
  }
  if (description.types == nullptr) {
    description = protocol_getMethodDescription(protocol, selector, YES, NO);
  }
  if (description.types == nullptr) {
    description = protocol_getMethodDescription(protocol, selector, NO, NO);
  }
  if (description.types == nullptr) {
    return Fail(error, [NSString stringWithFormat:@"%@ doesn't declare %@.", NSStringFromProtocol(protocol), selectorName]);
  }
  return @{@"types" : [NSString stringWithUTF8String:description.types]};
}

NSDictionary *AllocMethod(NSDictionary *params, NSString **error) {
  uint64_t size = [params[@"size"] unsignedLongLongValue];
  if (size == 0 || size > (64ULL << 20)) return Fail(error, @"size is 1 to 64 MiB.");
  void *buffer = calloc(1, (size_t)size);
  if (buffer == nullptr) return Fail(error, @"Couldn't allocate memory.");
  pthread_mutex_lock(&gLock);
  gAllocations[(uintptr_t)buffer] = buffer;
  pthread_mutex_unlock(&gLock);
  return @{@"address" : Hex((uint64_t)(uintptr_t)buffer)};
}

NSDictionary *FreeMethod(NSDictionary *params, NSString **error) {
  uint64_t address = 0;
  if (!ReadAddress(params[@"address"], &address) || address == 0) return Fail(error, @"address is missing.");
  pthread_mutex_lock(&gLock);
  auto it = gAllocations.find((uintptr_t)address);
  void *buffer = it == gAllocations.end() ? nullptr : it->second;
  if (buffer != nullptr) gAllocations.erase(it);
  pthread_mutex_unlock(&gLock);
  if (buffer == nullptr) return Fail(error, @"That address wasn't allocated by native.alloc.");
  free(buffer);
  return @{@"freed" : @YES};
}

NSDictionary *ReadMemoryMethod(NSDictionary *params, NSString **error) {
  uint64_t address = 0;
  if (!ReadAddress(params[@"address"], &address) || address == 0) return Fail(error, @"address is missing.");
  uint64_t length = [params[@"length"] unsignedLongLongValue];
  if (length > (16ULL << 20)) return Fail(error, @"Read at most 16 MiB at a time.");
  NSData *data = [NSData dataWithBytes:(const void *)(uintptr_t)address length:(NSUInteger)length];
  return @{@"base64" : [data base64EncodedStringWithOptions:0], @"length" : @(data.length)};
}

NSDictionary *WriteMemoryMethod(NSDictionary *params, NSString **error) {
  uint64_t address = 0;
  if (!ReadAddress(params[@"address"], &address) || address == 0) return Fail(error, @"address is missing.");
  NSString *base64 = [params[@"base64"] isKindOfClass:NSString.class] ? params[@"base64"] : @"";
  NSData *data = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
  if (data == nil) return Fail(error, @"base64 isn't valid data.");
  memcpy((void *)(uintptr_t)address, data.bytes, data.length);
  return @{@"written" : @(data.length)};
}

NSDictionary *BlockMethod(NSDictionary *params, NSString **error) {
  NSString *signature = [params[@"signature"] isKindOfClass:NSString.class] ? params[@"signature"] : nil;
  if (signature.length == 0) return Fail(error, @"signature is missing, like v@?@@@.");
  int arity = [params[@"arity"] intValue];
  BOOL retainArgs = [params[@"retainArgs"] boolValue];
  uintptr_t address = CreateBlock(signature.UTF8String, arity, retainArgs, error);
  if (address == 0) return nil;
  pthread_mutex_lock(&gLock);
  int slot = gSlotByBlock[address];
  pthread_mutex_unlock(&gLock);
  return @{@"address" : Hex((uint64_t)address), @"slot" : @(slot)};
}

NSDictionary *TakeBlockArgsMethod(NSDictionary *params, NSString **error) {
  if (![params[@"slot"] isKindOfClass:NSNumber.class]) return Fail(error, @"slot is missing.");
  int slot = [params[@"slot"] intValue];
  std::vector<uint64_t> args;
  bool called = false;
  pthread_mutex_lock(&gLock);
  auto it = gBlockArgs.find(slot);
  if (it != gBlockArgs.end()) {
    args = it->second;
    called = true;
    gBlockArgs.erase(it);
  }
  pthread_mutex_unlock(&gLock);
  NSMutableArray *values = [NSMutableArray arrayWithCapacity:args.size()];
  for (uint64_t value : args) [values addObject:Hex(value)];
  return @{@"called" : @(called), @"args" : values};
}

}  // namespace

NSDictionary<NSString *, id> *NBRun(NSString *method, NSDictionary<NSString *, id> *params, NSString **error) {
  if (![params isKindOfClass:NSDictionary.class]) params = @{};
  if ([method isEqualToString:@"symbol"]) {
    NSString *name = params[@"name"];
    if (![name isKindOfClass:NSString.class] || name.length == 0) return Fail(error, @"name is missing.");
    if ([params[@"framework"] isKindOfClass:NSString.class] && [params[@"framework"] length] > 0) {
      NSString *problem = LoadFramework(params[@"framework"]);
      if (problem != nil) return Fail(error, problem);
    }
    void *symbol = dlsym(RTLD_DEFAULT, [name UTF8String]);
    if (symbol == nullptr) {
      return Fail(error, [NSString stringWithFormat:@"%@ isn't in a loaded image. Pass framework to load one first.", name]);
    }
    return @{@"address" : Hex((uint64_t)(uintptr_t)symbol)};
  }
  if ([method isEqualToString:@"call"]) return CallMethod(params, error);
  if ([method isEqualToString:@"msgSend"]) return MsgSendMethod(params, error);
  if ([method isEqualToString:@"object"]) return ObjectMethod(params, error);
  if ([method isEqualToString:@"data"]) return DataMethod(params, error);
  if ([method isEqualToString:@"string"]) return StringMethod(params, error);
  if ([method isEqualToString:@"kvc"]) return KvcMethod(params, error);
  if ([method isEqualToString:@"protocol"]) return ProtocolMethod(params, error);
  if ([method isEqualToString:@"protocolMethodTypes"]) return ProtocolMethodTypesMethod(params, error);
  if ([method isEqualToString:@"alloc"]) return AllocMethod(params, error);
  if ([method isEqualToString:@"free"]) return FreeMethod(params, error);
  if ([method isEqualToString:@"readMemory"]) return ReadMemoryMethod(params, error);
  if ([method isEqualToString:@"writeMemory"]) return WriteMemoryMethod(params, error);
  if ([method isEqualToString:@"block"]) return BlockMethod(params, error);
  if ([method isEqualToString:@"takeBlockArgs"]) return TakeBlockArgsMethod(params, error);
  return Fail(error, [NSString stringWithFormat:@"native.%@ isn't a method.", method]);
}
