top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.continuwuity-ha = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      common = import ../../ceph/checks/common.nix {inherit top lib;};
      id = "777777777777";
      psk = meshFixture.secret "psk";
      candidate = {
        users.groups.matrix.gid = 15103;
        users.users.matrix = {
          isSystemUser = true;
          uid = 15103;
          group = "matrix";
        };
        system.services.matrix = {
          imports = [top.self.modules.service.continuwuity];
          idr.mesh = {
            inherit id;
            peers.${meshFixture.instances.alpha.id} = {
              inherit psk;
              inbound.client = {
                proto = "tcp";
                port = 8008;
              };
            };
          };
          services.storage = {
            imports = [nodes.alpha.system.services.ceph.idr.ceph.clients.app.module];
            idr.mesh.id = common.rbdFixture.clientId;
          };
          idr.continuwuity = {
            ha = {
              user = "matrix";
              client = "app";
              image = "rbd/disk";
            };
            settings.global = {
              server_name = "matrix.example.test";
              # Expose the public signing key to the test client.
              allow_federation = true;
            };
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "continuwuity-ha";
      nodes = lib.genAttrs ["alpha" "beta" "gamma"] (name: {
        imports = [(common.machine name)] ++ lib.optional (name != "alpha") candidate;
        virtualisation.memorySize = lib.mkOverride 40 4096;
        virtualisation.cores = lib.mkIf (name == "alpha") (lib.mkForce 4);
        system.services = lib.mkIf (name == "alpha") {
          ceph = common.rbdFixture.ceph;
          app.idr.mesh.peers.${id}.psk = psk;
        };
      });
      testScript =
        meshFixture.script
        + builtins.readFile ./client.py
        + ''
          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.succeed("systemctl start app ceph", "systemctl restart idr-mesh-declare@ceph")
          url = "http://${id}.mesh:8008"
          client = Matrix(alpha, "app", url)
          curl = "curl --noproxy '*' -fsS --max-time 15 "
          ready = inside(curl + url + "/_matrix/client/versions")
          mounted = "mountpoint -q /srv/continuwuity-matrix"

          def signing_keys():
              keys = client.request("GET", "/_matrix/key/v2/server")
              assert keys["server_name"] == "matrix.example.test"
              assert keys["verify_keys"]
              return keys["verify_keys"]

          def event_body(token, room, event):
              path = f"/_matrix/client/v3/rooms/{room}/event/{event}"
              return client.request("GET", path, token=token)["content"]["body"]

          with subtest("one candidate owns the image and issues a session"):
              alpha.wait_until_succeeds(ready, timeout=${toString nodes.beta.system.services.matrix.idr.mesh.singleton.healthTimeoutSeconds})
              owner, = [m for m in (beta, gamma) if m.execute(mounted)[0] == 0]
              standby = gamma if owner == beta else beta
              standby.fail("systemctl is-active matrix.service")
              keys = signing_keys()
              registration = owner.succeed("cat /run/continuwuity-matrix/first-account-token").strip()
              password = "fixture-matrix-password"
              token = client.register("alice", password, registration)
              room = client.request("POST", "/_matrix/client/v3/createRoom", {}, token)["room_id"]
              event = client.send(token, room, "before")
              media = curl + f"-H 'Authorization: Bearer {token}' "
              upload = inside(media + "--data-binary @- " + url + "/_matrix/media/v3/upload")
              alpha.succeed("head -c 1048576 /dev/urandom > /run/upload")
              result, response = alpha.execute(upload + " < /run/upload")
              assert result == 0, response
              owner.crash()

          with subtest("the same mesh endpoint serves the old session, room and media"):
              standby.wait_until_succeeds(mounted, timeout=110)
              alpha.wait_until_succeeds(ready, timeout=90)
              assert signing_keys() == keys
              assert event_body(token, room, event) == "before"
              mxc = json.loads(response)["content_uri"].removeprefix("mxc://")
              download = inside(media + url + "/_matrix/client/v1/media/download/" + mxc)
              result, output = alpha.execute(download + " | cmp - /run/upload")
              assert result == 0, output
              new_token = client.login("alice", password)
              new_event = client.send(new_token, room, "after")

          with subtest("the returning machine stays off the volume"):
              owner.start()
              owner.wait_for_unit("idr-mesh-netns@matrix.service")
              owner.wait_for_unit("multi-user.target")
              wait_mesh_idle(owner, "matrix")
              owner.fail(mounted, "systemctl is-active matrix.service")
              standby.succeed(mounted, "systemctl is-active matrix.service")
              assert event_body(token, room, new_event) == "after"
              post_return = client.send(token, room, "after return")
              assert event_body(new_token, room, post_return) == "after return"
        '';
    });
  };
}
