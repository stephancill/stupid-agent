// NativeScript's Objective-C API (Config, NativeScript) for Swift: the framework ships no module map.
// Linked on iOS only; on macOS this module is empty so `swift test` builds the package.
#if __has_include(<NativeScript/NativeScript.h>)
#import <NativeScript/NativeScript.h>
#endif
