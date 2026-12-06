#!/bin/bash
# macOS: double-click this in Finder. A Terminal window opens: drag camera clips or a folder of them
# into it (add an EDL exported from Resolve to denoise only the shots the edit uses) and press Return.
# Results go next to the clips (a denoised folder for selects). See README.md, "Denoising your clips".
# Each clip's noise is measured first and the strength picked to suit it (--preset auto); add
# --preset strong when running it from a terminal to always denoise at strong strength.
# From a terminal, ./denoise_clip.command takes the same arguments as denoise_clip.py.
cd "$(dirname "$0")" || exit 1
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"   # ffmpeg from Homebrew
if [ $# -eq 0 ]; then
  echo "Drag camera clips or a folder of them into this window (and an EDL to denoise only the"
  echo "edit's shots), then press Return:"
  IFS= read -r line
  eval "set -- $line"   # Terminal drops paths shell-escaped, separated by spaces
  [ $# -eq 0 ] && exit 0
fi
.venv/bin/python denoise_clip.py --preset auto "$@"
echo
read -r -p "Finished. Press Return to close this window. "
