# The certificates of a workload, whose main unit `owner` names, and where
# they are.
{
  top,
  lib,
}: rec {
  unit = owner: "${owner}-certificates";
  root = "/var/lib/idr-certificates";
  directory = owner: "${root}/${owner}";
  request = certificate: {inherit (certificate) domains uris client validDays;};
  # The ACME order proves only the mesh address. A client deployed first
  # must not record a certificate from the old template as the new one.
  provisioner = service: key: certificate: "${service}-${key}-${top.idr-lib.shortHash 16 (builtins.toJSON (request certificate))}";
  list = owner: authorities:
    lib.concatLists (lib.mapAttrsToList (authority: given:
      lib.mapAttrsToList (name: certificate: let
        key = "${authority}-${name}";
        # Replaced as a whole, so that a reader finds the key of its certificate.
        current = "${directory owner}/${key}/current";
      in {
        inherit authority name certificate key;
        directory = "${directory owner}/${key}";
        group = top.idr-lib.secretGroup "cert-${owner}-${key}";
        # Root's units that tell the followers of a renewed certificate.
        renewed = "${unit owner}-${key}-renewed";
        files = {
          cert = "${current}/cert.pem";
          certKey = "${current}/key.pem";
          certPem = "${current}/pair.pem";
        };
      })
      given.issue)
    authorities);
  # A file is a secret of the workload.
  secret = key: file: "certificate-${key}-${file}";
}
