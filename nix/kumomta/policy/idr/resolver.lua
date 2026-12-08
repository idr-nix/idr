-- KumoMTA resolves names on the internet only. The first resolver of the
-- workload's resolv.conf is the mesh's, which refuses other names: hickory
-- takes the refusal as the answer of its pool, and an aggregate of both
-- resolvers turns the internet's NXDOMAIN into an error, which defers mail
-- with DANE or without an MTA-STS policy. The internet resolvers follow it.
-- kumod reads them as it starts; the mesh restarts it when they change.
local kumo = require 'kumo'

local mod = {}

function mod.configure()
  local resolvers = kumo.dns.load_resolv_conf()
  table.remove(resolvers.name_servers, 1)
  -- Without internet resolvers, KumoMTA's default reads the file.
  if #resolvers.name_servers > 0 then
    kumo.dns.configure_resolver(resolvers)
  end
end

return mod
