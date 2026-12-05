@echo off
rem Drag camera clips (or a folder of them) onto this file to make small editing proxies (1920 wide,
rem ProRes 422 Proxy, with timecode and audio) into a proxies folder next to them. Edit those in
rem Resolve, export the timeline as an EDL, then drag the folder and the EDL onto denoise_clip.bat.
rem See README.md, "Denoising only what the edit uses".
"%~dp0.venv\Scripts\python.exe" "%~dp0denoise_clip.py" --proxy %*
pause
