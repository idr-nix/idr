{
  lib,
  buildGoModule,
  fetchFromGitHub,
  makeWrapper,
  ffmpeg-headless,
  lottieconverter,
}:
buildGoModule (final: {
  pname = "mautrix-telegram";
  version = "0.2612.0";
  src = fetchFromGitHub {
    owner = "mautrix";
    repo = "telegram";
    tag = "v${final.version}";
    hash = "sha256-sFx20KfkkdqBo2zVXr0Mpv/7d/xTjUeAFcGHsdvdY9M=";
  };
  patches = [./bot-token.patch];
  vendorHash = "sha256-84NDhpbqWoMlXIZCUS/XXi5glP0odiiX+zJ8uBfXfxQ=";
  subPackages = ["cmd/mautrix-telegram"];
  ldflags = ["-s" "-w" "-X=main.Tag=${final.src.tag}"];
  # The command has no tests, and checking would compile everything again.
  doCheck = false;
  nativeBuildInputs = [makeWrapper];
  postInstall = ''
    wrapProgram "$out/bin/mautrix-telegram" \
      --prefix PATH : ${lib.makeBinPath [ffmpeg-headless lottieconverter]}
  '';
  meta = {
    description = "Matrix-Telegram puppeting bridge";
    homepage = "https://github.com/mautrix/telegram";
    license = lib.licenses.agpl3Plus;
    platforms = lib.platforms.linux;
    mainProgram = "mautrix-telegram";
  };
})
