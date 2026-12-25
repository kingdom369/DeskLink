@echo off
rem Build with the C# compiler that ships with Windows (.NET Framework 4.8). Nothing to install.
setlocal
set FW=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319
set HERE=%~dp0
if not exist "%HERE%..\build" mkdir "%HERE%..\build"
"%FW%\csc.exe" /nologo /target:winexe /platform:x64 /optimize+ /langversion:5 /codepage:65001 ^
  /win32manifest:"%HERE%app.manifest" /win32icon:"%HERE%app.ico" ^
  /r:System.dll /r:System.Core.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll /r:System.Security.dll ^
  /r:"%FW%\System.Web.Extensions.dll" ^
  /out:"%HERE%..\build\DeskLink.exe" "%HERE%src\*.cs"
exit /b %ERRORLEVEL%
