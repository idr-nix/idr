{
  lib,
  buildGoModule,
  fetchFromGitHub,
}:
buildGoModule rec {
  pname = "percona-backup-mongodb";
  version = "2.17.1";
  src = fetchFromGitHub {
    owner = "percona";
    repo = pname;
    tag = "v${version}";
    hash = "sha256-x+N7VYuekb2jjUnyqRpLp3v6HWJLl3l9VxTu8waZE1U=";
  };
  vendorHash = null;
  subPackages = ["cmd/pbm" "cmd/pbm-agent"];
  ldflags = ["-s" "-w" "-X github.com/percona/percona-backup-mongodb/pbm/version.version=${version}"];
  meta = {
    license = lib.licenses.asl20;
    platforms = lib.platforms.linux;
  };
}
