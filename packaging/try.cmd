@echo off
cd /d "%~dp0"
build\gpu2exe --info
echo.
echo C:
build\gpu2exe examples\hello.c -o hello.exe && .\hello.exe
echo.
echo C++:
powershell -NoProfile -ExecutionPolicy Bypass -File cxx\cpp2exe.ps1 examples\hello.cpp -o hello2.exe && .\hello2.exe
echo.
pause
