# All processes sharing this mesh identity require the provider's firewall.
# A failed dependency does not retry a start. Want the setup units, check
# their completion on each start and let the program's normal retry apply.
name: let
  netns = "idr-mesh-netns@${name}.service";
  firewall = "idr-mesh-firewall@${name}.service";
in {
  wants = ["idr-mesh-agent.service" "idr-mesh-apply@${name}.service" netns firewall];
  requires = ["systemd-tmpfiles-setup.service"];
  partOf = [netns];
  after = [netns firewall "idr-mesh-firewall-refresh.service" "systemd-tmpfiles-setup.service"];
}
