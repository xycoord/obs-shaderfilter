@echo off
rem Drag camera clips (or a folder of them) onto this file to denoise them into ProRes 422 LT .mov
rem files next to the originals, ready for DaVinci Resolve. Drop an EDL exported from Resolve along
rem with them to denoise only the shots the edit uses (into a denoised folder). See README.md,
rem "Denoising your clips". Each clip's noise is measured first and the strength picked to suit it
rem (--preset auto, about 4-8 s a clip on the PC).
"%~dp0.venv\Scripts\python.exe" "%~dp0denoise_clip.py" --preset auto %*
pause
