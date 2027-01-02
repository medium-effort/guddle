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
bool running();
// Starts the background process and waits until it is ready. Prints an error if that fails.
// microbatch_ms is passed to the server when >= 0; -1 uses its env/default.
bool start(int microbatch_ms = -1);
// Quiet automatic start (for example from compile-only --from-ir): no error output on failure and
// a caller-chosen idle timeout in milliseconds (0 uses the manual start timeout).
bool start_auto(unsigned long long idle_ms, int microbatch_ms = -1);
// Stops it, also when it is busy. Returns false if it does not stop.
bool stop();
// Sends a request and waits for the answer. False if there is no background process or it broke off.
bool call(const std::string& request, std::string& response);

// ---- in the background process ----
using BatchHandler = std::function<std::vector<std::string>(const std::vector<std::string>& requests)>;
using BatchPredicate = std::function<bool(const std::string& request)>;
// Answers one or more connected requests until it is stopped or idle for too long. When
// microbatch_ms > 0 and the first request satisfies coalescable, more clients connecting within
// that window (up to max_batch) are passed to handler together. Returns the exit code.
int serve(const BatchHandler& handler, const BatchPredicate& coalescable,
          unsigned long long idle_ms = 0, unsigned int microbatch_ms = 0,
          unsigned int max_batch = 1);
// Answers the current request(s) and makes room for a new background process. For use before _exit().
void answer_and_replace(const std::string& response);

}
