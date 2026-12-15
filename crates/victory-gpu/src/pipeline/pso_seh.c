#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stddef.h>
#include <stdint.h>

typedef void (*victory_pso_fn)(void* ctx);

#ifdef _MSC_VER
static int filter_read_av(
    EXCEPTION_POINTERS* ep,
    wchar_t* mod_buf,
    size_t mod_cap,
    uint64_t* fault_addr,
    uint64_t* fault_ip
) {
    if (!ep || !ep->ExceptionRecord) {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    if (ep->ExceptionRecord->ExceptionCode != EXCEPTION_ACCESS_VIOLATION) {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    /* Catch read access violations inside driver shader compilers (ExceptionInformation[0] == 0). */
    if (ep->ExceptionRecord->NumberParameters >= 1 && ep->ExceptionRecord->ExceptionInformation[0] != 0) {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    if (fault_ip) {
        *fault_ip = (uint64_t)(uintptr_t)ep->ExceptionRecord->ExceptionAddress;
    }
    if (fault_addr && ep->ExceptionRecord->NumberParameters >= 2) {
        *fault_addr = (uint64_t)ep->ExceptionRecord->ExceptionInformation[1];
    }
    if (mod_buf && mod_cap > 0) {
        mod_buf[0] = L'\0';
        HMODULE mod = NULL;
        if (GetModuleHandleExW(
                GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                (LPCWSTR)ep->ExceptionRecord->ExceptionAddress,
                &mod) && mod) {
            GetModuleFileNameW(mod, mod_buf, (DWORD)mod_cap);
        }
    }
    return EXCEPTION_EXECUTE_HANDLER;
}

int victory_pso_seh_call(
    victory_pso_fn fn,
    void* ctx,
    wchar_t* mod_buf,
    size_t mod_cap,
    uint64_t* fault_addr,
    uint64_t* fault_ip
) {
    if (!fn) return 0;
    __try {
        fn(ctx);
        return 0;
    } __except (filter_read_av(GetExceptionInformation(), mod_buf, mod_cap, fault_addr, fault_ip)) {
        return 1;
    }
}

__declspec(noinline)
void victory_pso_seh_trigger_test_read_av(void* out_sink) {
    volatile const uint32_t* bad = (volatile const uint32_t*)(uintptr_t)0x10;
    uint32_t v = *bad;
    if (out_sink) {
        *(volatile uint32_t*)out_sink = v;
    }
}
#else
int victory_pso_seh_call(
    victory_pso_fn fn,
    void* ctx,
    wchar_t* mod_buf,
    size_t mod_cap,
    uint64_t* fault_addr,
    uint64_t* fault_ip
) {
    (void)mod_buf;
    (void)mod_cap;
    (void)fault_addr;
    (void)fault_ip;
    if (fn) fn(ctx);
    return 0;
}

void victory_pso_seh_trigger_test_read_av(void* out_sink) {
    (void)out_sink;
}
#endif
