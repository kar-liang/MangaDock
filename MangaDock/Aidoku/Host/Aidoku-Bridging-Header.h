// MangaDock 的 bridging header，只暴露 Aidoku WASM 桥接层。
// Wasm3 本体的头文件不进 Swift，避免类型污染和编译变慢。
#import "AidokuWasmBridge.h"
