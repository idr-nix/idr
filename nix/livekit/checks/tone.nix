pkgs:
pkgs.runCommand "livekit-tone.ogg" {nativeBuildInputs = [pkgs.ffmpeg-headless];} ''
  ffmpeg -loglevel error -f lavfi -i sine=frequency=440:duration=600 -c:a libopus -frame_duration 20 -page_duration 20000 -f ogg "$out"
''
