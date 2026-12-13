-- KumoMTA's traffic shaping automation daemon, for the kumod in its workload,
-- with the gateway's shaping data.
local kumo = require 'kumo'
local tsa = require 'tsa'

local config = kumo.json_load(os.getenv 'IDR_KUMOMTA_CONFIG')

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
