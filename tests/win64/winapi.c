#include <winsock2.h>
#include <windows.h>
#include <process.h>
#include <shlwapi.h>
#include <stdio.h>
static volatile LONG n; static volatile LONG64 n64; static CRITICAL_SECTION cs; static int plain;
static DWORD WINAPI work(LPVOID p) { int i; for (i = 0; i < 100000; i++) { InterlockedIncrement(&n); InterlockedExchangeAdd64(&n64, 3); EnterCriticalSection(&cs); plain++; LeaveCriticalSection(&cs); } return (DWORD)(INT_PTR)p; }
static LRESULT CALLBACK proc(HWND h, UINT m, WPARAM w, LPARAM l) { if (m == WM_USER) { PostQuitMessage((int)w); return 0; } return DefWindowProcW(h, m, w, l); }
int main(void) {
    HANDLE t[4]; int i; DWORD code = 0; WSADATA wd; WNDCLASSW wc = {0}; HWND h; MSG msg; wchar_t buf[64];
    InitializeCriticalSection(&cs);
    for (i = 0; i < 4; i++) t[i] = CreateThread(NULL, 0, work, (LPVOID)(INT_PTR)(i + 40), 0, NULL);
    WaitForMultipleObjects(4, t, TRUE, INFINITE); GetExitCodeThread(t[2], &code);
    printf("threads %ld %lld %d exit %lu\n", (long)n, (long long)n64, plain, (unsigned long)code);
    printf("cas %ld %ld\n", (long)InterlockedCompareExchange(&n, 7, 400000), (long)n);
    printf("wsa %d\n", WSAStartup(MAKEWORD(2, 2), &wd)); WSACleanup();
    wc.lpfnWndProc = proc; wc.hInstance = GetModuleHandleW(NULL); wc.lpszClassName = L"g2e"; RegisterClassW(&wc);
    h = CreateWindowExW(0, L"g2e", L"title", 0, 0, 0, 10, 10, HWND_MESSAGE, NULL, wc.hInstance, NULL);
    PostMessageW(h, WM_USER, 55, 0); while (GetMessageW(&msg, NULL, 0, 0) > 0) DispatchMessageW(&msg);
    printf("window %d quit %d\n", h != NULL, (int)msg.wParam);
    wsprintfW(buf, L"%s-%d", L"wide", 5); printf("%ls %d\n", buf, (int)PathFileExistsA("."));
    return 0;
}
