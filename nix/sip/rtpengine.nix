{
  lib,
  stdenv,
  fetchFromGitHub,
  pkg-config,
  perl,
  gperf,
  glib,
  json-glib,
  libevent,
  libpcap,
  libmnl,
  libnftnl,
  libwebsockets,
  hiredis,
  curl,
  openssl,
  pcre2,
  zlib,
  systemdLibs,
  ffmpeg-headless,
  spandsp,
  libopus,
  libjwt,
  mariadb-connector-c,
  ncurses,
  versionCheckHook,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "rtpengine";
  version = "13.5.1.31";

  # The mr13.5 series has long-term support.
  src = fetchFromGitHub {
    owner = "sipwise";
    repo = "rtpengine";
    tag = "mr${finalAttrs.version}";
    hash = "sha256-/KoOUwEbfx6PYnWIdlILbiE7GkD3OvbYUvZ89gq/MSA=";
  };

  nativeBuildInputs = [pkg-config perl gperf];
  # Transcoding uses ffmpeg, spandsp and opus, and the T.38 gateway and the
  # detection of DTMF tones spandsp; G.729 is left out.
  buildInputs = [
    glib
    json-glib
    libevent
    libpcap
    libmnl
    libnftnl
    libwebsockets
    hiredis
    curl
    openssl
    pcre2
    zlib
    systemdLibs
    ffmpeg-headless
    spandsp
    libopus
    libjwt
    mariadb-connector-c
    ncurses
  ];
  strictDeps = true;

  # Restored calls keep the SRTP indexes of what they send, the keys of their
  # DTLS handshakes and their recording channels. Without the kernel module,
  # recorded calls' media reaches the recording daemon over Unix sockets, and
  # the daemon takes the calls already in its spool when it starts, and writes
  # a finished recording out before it tells of it.
  patches = [./rtpengine-restore.patch ./rtpengine-recording.patch];

  postPatch = ''
    patchShebangs utils
  '';

  makeFlags = [
    "-C"
    "daemon"
    "rtpengine"
    "RTPENGINE_VERSION=${finalAttrs.version}"
    "DEB_BUILD_PROFILES=pkg.ngcp-rtpengine.nobcg729"
  ];
  enableParallelBuilding = true;

  # The recording daemon, which writes recorded calls' audio files.
  postBuild = ''
    make -C recording-daemon rtpengine-recording -j$NIX_BUILD_CORES \
      RTPENGINE_VERSION=${finalAttrs.version} DEB_BUILD_PROFILES=pkg.ngcp-rtpengine.nobcg729
  '';

  installPhase = ''
    runHook preInstall
    install -D -m755 daemon/rtpengine "$out/bin/rtpengine"
    install -D -m755 recording-daemon/rtpengine-recording "$out/bin/rtpengine-recording"
    runHook postInstall
  '';

  nativeInstallCheckInputs = [versionCheckHook];
  doInstallCheck = true;

  meta = {
    description = "Proxy for RTP and other media streams, controlled by a SIP proxy";
    homepage = "https://github.com/sipwise/rtpengine";
    changelog = "https://github.com/sipwise/rtpengine/releases/tag/mr${finalAttrs.version}";
    license = lib.licenses.gpl3Plus;
    platforms = lib.platforms.linux;
    mainProgram = "rtpengine";
  };
})
