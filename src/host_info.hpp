#pragma once

// Prints what a report about gpu2exe needs: graphics card, driver, Visual Studio, Windows and processor.
// Contains no names, folders or serial numbers, because people paste it into public issues.
namespace host_info {

int print(const char* version);

}
