#pragma once

namespace drv {

// Resident warm-hit daemon. The client path is an early fast path in the
// driver entry point; any pipe or daemon failure falls back to the normal
// in-process driver. Set the configured DRIVER_DAEMON variable to 0 to disable both.
bool driver_daemon_disabled();
int driver_daemon_try_client(int argc, wchar_t** wargv);
int driver_daemon_server_main();
int driver_daemon_stop();
int driver_daemon_status();

}  // namespace drv
