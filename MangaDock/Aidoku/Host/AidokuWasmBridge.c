// AidokuWasmBridge.c
//
// Wasm3 的薄封装。所有 import 共用一个 raw function 跳板：
// userdata 里带 import 编号和参数个数，跳板把 _sp 栈槽里的
// i32 参数摘出来，回调 Swift 的 dispatch，再把返回值写回
// _sp[0]。这样 Swift 侧只需要一个 @convention(c) 全局函数。
//
// _sp 约定（wasm3.h 注释）：返回值槽在最前面，参数跟在后面，
// 每个槽是一个 uint64_t。无返回值时参数从 _sp[0] 开始。

#include "AidokuWasmBridge.h"
#include "wasm3/wasm3.h"

#include <stdlib.h>
#include <string.h>

#define AIDOKU_MAX_IMPORTS 128

typedef struct {
    AidokuWasm *owner;
    int32_t importId;
    int32_t argc;
    int hasReturn;
} AidokuImportSlot;

struct AidokuWasm {
    IM3Environment env;
    IM3Runtime runtime;
    IM3Module module;
    void *host;
    AidokuHostDispatch dispatch;
    AidokuImportSlot slots[AIDOKU_MAX_IMPORTS];
    int slotCount;
    int loaded;
};

static void writeErr(char *errBuf, uint32_t errBufSize, const char *message) {
    if (!errBuf || errBufSize == 0) return;
    if (!message) message = "unknown wasm error";
    strncpy(errBuf, message, errBufSize - 1);
    errBuf[errBufSize - 1] = '\0';
}

static const void *aidoku_raw_call(IM3Runtime runtime,
                                   IM3ImportContext ctx,
                                   uint64_t *sp,
                                   void *mem) {
    (void)runtime;
    AidokuImportSlot *slot = (AidokuImportSlot *)ctx->userdata;
    AidokuWasm *wasm = slot->owner;

    int32_t args[8];
    int32_t argc = slot->argc;
    if (argc > 8) argc = 8;
    uint64_t *argSlots = sp + (slot->hasReturn ? 1 : 0);
    for (int32_t i = 0; i < argc; i++) {
        args[i] = (int32_t)(uint32_t)argSlots[i];
    }

    uint32_t memSize = (uint32_t)m3_GetMemorySizeAt(mem);
    int32_t result = wasm->dispatch(wasm->host, slot->importId,
                                    args, argc, mem, memSize);
    // INT32_MIN 是约定的 trap 信号（env.abort 用）：正常错误码都是
    // 小负数，不会撞上。
    if (result == INT32_MIN) {
        return "host abort";
    }
    if (slot->hasReturn) {
        sp[0] = (uint64_t)(uint32_t)result;
    }
    return m3Err_none;
}

AidokuWasm *aidoku_wasm_create(const uint8_t *wasmBytes,
                               uint32_t wasmSize,
                               uint32_t stackSize,
                               void *host,
                               AidokuHostDispatch dispatch,
                               char *errBuf,
                               uint32_t errBufSize) {
    AidokuWasm *wasm = (AidokuWasm *)calloc(1, sizeof(AidokuWasm));
    if (!wasm) {
        writeErr(errBuf, errBufSize, "out of memory");
        return NULL;
    }
    wasm->host = host;
    wasm->dispatch = dispatch;

    wasm->env = m3_NewEnvironment();
    if (!wasm->env) {
        writeErr(errBuf, errBufSize, "m3_NewEnvironment failed");
        free(wasm);
        return NULL;
    }
    wasm->runtime = m3_NewRuntime(wasm->env, stackSize, wasm);
    if (!wasm->runtime) {
        writeErr(errBuf, errBufSize, "m3_NewRuntime failed");
        m3_FreeEnvironment(wasm->env);
        free(wasm);
        return NULL;
    }
    // guest 内存上限 256MB：图源是第三方代码，不能让它把 App 内存吃光。
    // 限制设置失败不致命（个别构建可能不支持），忽略返回值。
    (void)m3_SetResourceLimit(wasm->runtime, c_m3Limit_MemoryBytes,
                              256ull * 1024 * 1024);

    M3Result result = m3_ParseModule(wasm->env, &wasm->module,
                                     wasmBytes, wasmSize);
    if (result) {
        writeErr(errBuf, errBufSize, result);
        m3_FreeRuntime(wasm->runtime);
        m3_FreeEnvironment(wasm->env);
        free(wasm);
        return NULL;
    }
    return wasm;
}

int aidoku_wasm_link_import(AidokuWasm *wasm,
                            const char *moduleName,
                            const char *functionName,
                            const char *signature,
                            int32_t importId,
                            char *errBuf,
                            uint32_t errBufSize) {
    if (!wasm || !moduleName || !functionName || !signature) {
        writeErr(errBuf, errBufSize, "null argument");
        return -1;
    }
    if (wasm->slotCount >= AIDOKU_MAX_IMPORTS) {
        writeErr(errBuf, errBufSize, "too many imports");
        return -1;
    }
    // 从签名 "i(ii)" / "v()" 里数参数个数、看有没有返回值。
    int hasReturn = (signature[0] != 'v');
    int32_t argc = 0;
    const char *open = strchr(signature, '(');
    const char *close = strchr(signature, ')');
    if (open && close && close > open + 1) {
        argc = (int32_t)(close - open - 1);
    }

    AidokuImportSlot *slot = &wasm->slots[wasm->slotCount];
    slot->owner = wasm;
    slot->importId = importId;
    slot->argc = argc;
    slot->hasReturn = hasReturn;

    M3Result result = m3_LinkRawFunctionEx(wasm->module, moduleName,
                                           functionName, signature,
                                           &aidoku_raw_call, slot);
    if (result) {
        writeErr(errBuf, errBufSize, result);
        return -1;
    }
    wasm->slotCount++;
    return 0;
}

int aidoku_wasm_load(AidokuWasm *wasm, char *errBuf, uint32_t errBufSize) {
    if (!wasm) {
        writeErr(errBuf, errBufSize, "null runtime");
        return -1;
    }
    if (wasm->loaded) return 0;
    M3Result result = m3_LoadModule(wasm->runtime, wasm->module);
    if (result) {
        writeErr(errBuf, errBufSize, result);
        return -1;
    }
    wasm->loaded = 1;
    return 0;
}

int aidoku_wasm_call(AidokuWasm *wasm,
                     const char *functionName,
                     const int32_t *args,
                     int32_t argc,
                     int32_t *outResult,
                     char *errBuf,
                     uint32_t errBufSize) {
    if (!wasm || !functionName || (argc > 0 && !args)) {
        writeErr(errBuf, errBufSize, "null argument");
        return -1;
    }
    IM3Function function = NULL;
    M3Result result = m3_FindFunction(&function, wasm->runtime, functionName);
    if (result || !function) {
        writeErr(errBuf, errBufSize,
                 result ? result : "function not found");
        return -1;
    }

    // m3_Call 要的是指向每个参数的指针数组。
    const void *argPtrs[8];
    if (argc > 8) argc = 8;
    for (int32_t i = 0; i < argc; i++) {
        argPtrs[i] = &args[i];
    }
    result = m3_Call(function, (uint32_t)argc, argPtrs);
    if (result) {
        // trap 信息尽量带上，UI 和日志里能看懂发生了什么。
        M3ErrorInfo info;
        memset(&info, 0, sizeof(info));
        m3_GetErrorInfo(wasm->runtime, &info);
        if (info.message && info.message[0]) {
            writeErr(errBuf, errBufSize, info.message);
        } else {
            writeErr(errBuf, errBufSize, result);
        }
        return -1;
    }

    if (outResult && m3_GetRetCount(function) > 0) {
        int32_t value = 0;
        const void *retPtrs[1] = { &value };
        result = m3_GetResults(function, 1, retPtrs);
        if (result) {
            writeErr(errBuf, errBufSize, result);
            return -1;
        }
        *outResult = value;
    }
    return 0;
}

uint8_t *aidoku_wasm_memory(AidokuWasm *wasm, uint32_t *outSize) {
    if (!wasm) {
        if (outSize) *outSize = 0;
        return NULL;
    }
    size_t size = 0;
    uint8_t *memory = m3_GetMemory(wasm->module, &size, 0);
    if (outSize) *outSize = (uint32_t)size;
    return memory;
}

void aidoku_wasm_free(AidokuWasm *wasm) {
    if (!wasm) return;
    // LoadModule 之后模块归 runtime 所有，FreeRuntime 一起释放；
    // 没 load 过的模块要单独 FreeModule。
    if (wasm->runtime) {
        if (!wasm->loaded && wasm->module) {
            m3_FreeModule(wasm->module);
        }
        m3_FreeRuntime(wasm->runtime);
    }
    if (wasm->env) m3_FreeEnvironment(wasm->env);
    free(wasm);
}
