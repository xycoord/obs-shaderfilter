@echo off
rem Drag camera clips (or a folder of them) onto this file to denoise them into ProRes 422 LT .mov
rem files next to the originals, ready for DaVinci Resolve. See README.md, "Denoising your clips".
"%~dp0.venv\Scripts\python.exe" "%~dp0denoise_clip.py" %*
pause
