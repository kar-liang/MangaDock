// AidokuWasmBridge.h
//
// Swift 与 Wasm3 之间的唯一接口。把 Wasm3 的 C API 全部关在
// AidokuWasmBridge.c 里，Swift 侧只见这几个函数 —— 这样不用在
// Swift 里拼 @convention(c) 函数指针和 Wasm3 的栈槽约定，
// 编译期能查的类型也只剩普通指针/整数。
//
// 约定：guest 导出函数参数与返回值都是 i32；host import 多数
// 也是 i32，例外是 std.current_date / std.parse_date 返回 f64、
// net.set_timeout 第二个参数是 f64。所以 import 回调的参数与
// 结果都走 uint64 槽位（i32 放低 32 位，f64 放位模式），
// 与 Wasm3 的 _sp 槽位布局一致。import 的实际逻辑在 Swift 侧，
// 通过 AidokuHostDispatch 回调进来。

#ifndef AidokuWasmBridge_h
#define AidokuWasmBridge_h

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AidokuWasm AidokuWasm;

/// Swift 侧 host import 分发回调。
/// - host: 创建 runtime 时传入的上下文指针（Swift 对象的 Unmanaged 指针）
/// - importId: aidoku_wasm_link_import 注册时给的编号
/// - args: guest 传来的参数槽位数组（uint64，长度 argc；
///   i32 在低 32 位，f64 是位模式）
/// - mem / memSize: guest 线性内存基址与当前大小，读写必须做边界检查
/// - outResult: import 返回值的槽位（i32 低 32 位 / f64 位模式），
///   无返回值的 import 忽略
/// 返回 0 表示正常（结果已写 outResult）；返回 INT32_MIN 表示
/// 要求 trap（env.abort 用）。
typedef int32_t (*AidokuHostDispatch)(void *_Nullable host,
                                      int32_t importId,
                                      const uint64_t *_Nullable args,
                                      int32_t argc,
                                      void *_Nullable mem,
                                      uint32_t memSize,
                                      uint64_t *_Nullable outResult);

/// 创建 runtime 并解析模块。wasmBytes 必须在 aidoku_wasm_free 之前保持有效
/// （Wasm3 不拷贝字节码）。stackSize 为 guest 栈字节数。
/// 失败返回 NULL，错误信息写入 errBuf（可为 NULL）。
AidokuWasm *_Nullable aidoku_wasm_create(const uint8_t *_Nonnull wasmBytes,
                               uint32_t wasmSize,
                               uint32_t stackSize,
                               void *_Nullable host,
                               AidokuHostDispatch _Nonnull dispatch,
                               char *_Nullable errBuf,
                               uint32_t errBufSize);

/// 注册一个 host import。signature 是 Wasm3 格式，如 "i(ii)" /
/// "v(ii)" / "F()"（F=f64）。
/// 必须在 aidoku_wasm_load 之后调用（这版 Wasm3 的 LinkRawFunction
/// 要求模块已 load，顺序反了会报 "module that is not loaded"；
/// 已用包子漫画的 main.wasm 在 Linux 上实测确认）。
/// 成功返回 0，失败返回非 0 并写 errBuf。
/// 注意：源没用到的 import 注册失败是正常的（Wasm3 找不到对应 import），
/// 调用方应忽略这类失败 —— 真正缺失的 import 会在 load 时报错。
int aidoku_wasm_link_import(AidokuWasm *_Nonnull wasm,
                            const char *_Nonnull moduleName,
                            const char *_Nonnull functionName,
                            const char *_Nonnull signature,
                            int32_t importId,
                            char *_Nullable errBuf,
                            uint32_t errBufSize);

/// 实例化模块（链接 import、跑全局初始化）。成功返回 0。
int aidoku_wasm_load(AidokuWasm *_Nonnull wasm, char *_Nullable errBuf, uint32_t errBufSize);

/// 调用一个导出函数，参数全是 i32，返回值写 *outResult（函数无返回值时忽略）。
/// 成功返回 0；trap/找不到函数返回非 0 并写 errBuf。
int aidoku_wasm_call(AidokuWasm *_Nonnull wasm,
                     const char *_Nonnull functionName,
                     const int32_t *_Nullable args,
                     int32_t argc,
                     int32_t *_Nullable outResult,
                     char *_Nullable errBuf,
                     uint32_t errBufSize);

/// guest 线性内存基址与大小。内存可能因 memory.grow 搬家，
/// 每次用之前都要重新取，不能缓存指针跨调用。
uint8_t *_Nullable aidoku_wasm_memory(AidokuWasm *_Nonnull wasm, uint32_t *_Nullable outSize);

void aidoku_wasm_free(AidokuWasm *_Nullable wasm);

#ifdef __cplusplus
}
#endif

#endif /* AidokuWasmBridge_h */
