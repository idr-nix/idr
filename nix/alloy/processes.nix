# Every process of the machine with the outermost unit that it runs in, as
# journald names it: of a NixOS container's process, the container's unit on
# the machine. A process outside every unit that can run one, as a kernel
# thread, gets none. The eBPF profiler, and the collector of what Beyla
# records, tell the source by it.
{
  block,
  expr,
}: {
  "discovery.process".units = {
    # A process is found from its discovery on.
    refresh_interval = "10s";
    discover_config = block {
      cgroup_path = true;
      exe = false;
      cwd = false;
      commandline = false;
      username = false;
      uid = false;
      container_id = false;
    };
  };
  "discovery.relabel".units = {
    targets = expr "discovery.process.units.targets";
    rule = block {
      source_labels = ["__meta_process_cgroup_path"];
      regex = "0::/(?:[^/]+/)*?([^/]+\\.(?:service|scope|socket|mount|swap))(?:/.*)?";
      target_label = "unit";
    };
  };
}
