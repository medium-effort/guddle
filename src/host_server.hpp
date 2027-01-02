#pragma once
#include <functional>
#include <string>
#include <vector>

// Background process that keeps CUDA started, so that a compile only takes as long as its GPU work.
//
// `gpu2exe --server-start` starts it; from then on every gpu2exe command of the same user and the same
// gpu2exe.exe sends its compile to it through a named pipe. Compile-only --from-ir also starts it
// quietly on demand with a shorter idle timeout and falls back to a local process if it cannot start.
// The pipe only accepts the user who started it, on this computer.
namespace host_server {

// ---- in a normal command ----
// `config` identifies startup-scoped server settings (microbatch, memo, pass settings). Servers
// with a different config or build identity are not reused; a start request replaces them.
bool running(const std::string& config = std::string());
// Starts the background process and waits until it is ready. Prints an error if that fails.
bool start(const std::string& config, unsigned int microbatch_ms);
// Quiet automatic start (for example from compile-only --from-ir): no error output on failure and
// a caller-chosen idle timeout in milliseconds (0 uses the manual start timeout).
bool start_auto(const std::string& config, unsigned long long idle_ms, unsigned int microbatch_ms);
// Stops every server configuration of this build, also when a server is busy. Returns false if it does not stop.
bool stop();
// Sends a request and waits for the answer. False if there is no background process or it broke off.
// When exact_config is false, an already-running server of this build is used even if its
// startup-scoped configuration differs from `config`.
bool call(const std::string& config, bool exact_config, const std::string& request, std::string& response);

// ---- in the background process ----
using BatchHandler = std::function<std::vector<std::string>(const std::vector<std::string>& requests)>;
using BatchPredicate = std::function<bool(const std::string& request)>;
using IdleHandler = std::function<void()>;
// Answers one or more connected requests until it is stopped or idle for too long. When
// microbatch_ms > 0 and the first request satisfies coalescable, more clients connecting within
// that window (up to max_batch) are passed to handler together. After idle_release_ms without a
// new request, on_idle is called once per idle period (used to release resident GPU workspaces).
// Returns the exit code.
int serve(const std::string& config,
          const BatchHandler& handler, const BatchPredicate& coalescable,
          unsigned long long idle_ms = 0, unsigned int microbatch_ms = 0,
          unsigned int max_batch = 1, unsigned int idle_release_ms = 0,
          const IdleHandler& on_idle = {});
// Answers the current request(s) and makes room for a new background process. For use before _exit().
void answer_and_replace(const std::string& response);

}
