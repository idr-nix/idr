-- Mail for a domain that a client receives goes to the client's ready
-- instances, which the mesh lists in the peer's file; the config monitor
-- watches the file, so that a new epoch follows its changes.
local kumo = require 'kumo'

local mod = { capture_queue = 'idr-capture.invalid' }

-- Addresses as kumod takes them resolved: an IPv6 address with a port is no
-- name that it resolves.
local function host(received, address)
  return {
    name = received.name,
    addr = string.format('[%s]:%d', address, received.port),
  }
end

local function hosts(received, params)
  local found, peers = pcall(kumo.json_load, received.peers)
  local list = {}
  for _, instance in ipairs(found and peers.instances or {}) do
    table.insert(list, host(received, instance.address))
  end
  if #list == 0 then
    -- A reload can see a peer go away and come back between two identical
    -- monitor snapshots. Don't wait for another deployment to discover it.
    params.refresh_strategy = 'Ttl'
    params.refresh_interval = params.refresh_interval or '10 seconds'
    -- The client's network address, which no instance has: the delivery
    -- fails at once, and the mail waits for its next attempt. Without a host,
    -- kumod would look up the domain's MX hosts, which are the gateways.
    table.insert(list, host(received, received.network))
  else
    params.refresh_strategy = 'Epoch'
  end
  return list
end

-- settings gives the queue data's settings for a domain.
function mod.setup(config, settings)
  kumo.on('get_queue_config', function(domain)
    if domain == mod.capture_queue then
      -- Copies can outlive capture. Retry on the gateway's unassigned
      -- network address then. Loopback causes a permanent 550 in kumod.
      local params = {
        retry_interval = '10 seconds',
        max_retry_interval = '5 minutes',
        refresh_strategy = 'Epoch',
      }
      local targets = config.capture and hosts(config.capture, params)
        or { host({ name = mod.capture_queue, port = 25 }, config.gatewayNetwork) }
      params.protocol = { smtp = { mx_list = targets } }
      return kumo.make_queue_config(params)
    end
    local received = config.received[domain]
    -- Nothing, rather than nil, lets the next handler answer.
    if not received then
      return
    end
    local params = settings(domain) or {}
    -- Egress sources are for the internet.
    params.egress_pool = nil
    params.protocol = { smtp = { mx_list = hosts(received, params) } }
    return kumo.make_queue_config(params)
  end)
end

return mod
