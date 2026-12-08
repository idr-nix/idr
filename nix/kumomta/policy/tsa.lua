-- KumoMTA's traffic shaping automation daemon, for the kumod in its workload,
-- with the gateway's shaping data.
local kumo = require 'kumo'
local tsa = require 'tsa'
local resolver = require 'idr.resolver'

local config = kumo.json_load(os.getenv 'IDR_KUMOMTA_CONFIG')

-- The first load of the shaping data, which looks up MX hosts, comes before
-- tsa_init.
resolver.configure()

kumo.on('tsa_init', function()
  tsa.configure_tsa_db_path(os.getenv 'STATE_DIRECTORY' .. '/tsa.db')
  tsa.start_http_listener {
    listen = '[::1]:8008',
    trusted_hosts = { '::1' },
  }
end)

local load = kumo.memoize(kumo.shaping.load, {
  name = 'tsa_load_shaping_data',
  ttl = '5 minutes',
  capacity = 4,
})

kumo.on('tsa_load_shaping_data', function()
  return load(config.shaping)
end)
