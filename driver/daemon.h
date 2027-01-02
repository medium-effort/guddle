#pragma once

namespace drv {

// Resident warm-hit daemon. The client path is an early fast path in the
// driver entry point. A pre-send connect failure or explicit miss/error response
// returns -1 so the caller can safely run the normal in-process driver. A failure
// after the request was sent returns a non-negative error code without falling
// back, since the daemon may already have committed outputs/state. Set the
// configured DRIVER_DAEMON variable to 0 to disable both.
bool driver_daemon_disabled();
int driver_daemon_try_client(int argc, wchar_t** wargv);
int driver_daemon_server_main();
int driver_daemon_stop();
int driver_daemon_status();

}  // namespace drv
