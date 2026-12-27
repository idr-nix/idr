-- kumod's policy for an IDR mail gateway: KumoMTA's helpers with the data of
-- idr.kumomta, its clients known by their mesh addresses, and the operator's
-- policy in between. IDR_KUMOMTA_CONFIG names the settings that the service
-- module writes; a new epoch loads them anew.
local kumo = require 'kumo'
local mesh = require 'idr.mesh'
local twilio = require 'idr.twilio'

local config = kumo.json_load(os.getenv 'IDR_KUMOMTA_CONFIG')
config.received = kumo.domain_map.new(config.received)
local state = os.getenv 'STATE_DIRECTORY'
local tsa = 'http://[::1]:8008'

-- The operator's handlers of the events that IDR handles itself run after
-- IDR's. Helpers call kumo.on through this table too.
local register = kumo.on
local operator_policy = true
local has_twilio = next(config.twilio) ~= nil
local collected = {
  init = {},
  smtp_server_ehlo = {},
  smtp_server_split_transaction = (config.capture or has_twilio) and {} or nil,
  smtp_server_message_received = {},
}
kumo.on = function(name, handler)
  -- A fallback relay or spool migration must never rebind an inbox copy,
  -- including copies left in the spool after capture was switched off.
  if name == 'spool_message_enumerated'
    or name == 'requeue_message'
    or name == 'throttle_insert_ready_queue'
  then
    -- Keep the queue helper's per-tenant throttles even on frozen routes.
    local rebind = operator_policy or name ~= 'throttle_insert_ready_queue'
    register(name, function(msg, ...)
      if msg:get_meta 'queue' ~= mesh.capture_queue and not (rebind and msg:get_meta 'x_idr_twilio') then
        return handler(msg, ...)
      end
    end)
  elseif collected[name] then
    table.insert(collected[name], handler)
  else
    register(name, handler)
  end
end

-- First, as the queue helper answers every domain.
local queue_helper
twilio.setup(config, function(...)
  return queue_helper:resolve_config(...)
end)
mesh.setup(config, function(domain)
  return queue_helper:resolve_config(domain)
end)

dofile(config.policy)
operator_policy = false

local shaper = require('policy-extras.shaping'):setup_with_automation {
  no_default_files = true,
  extra_files = config.shaping,
  publish = config.tsa and { tsa } or nil,
  subscribe = config.tsa and { tsa } or nil,
}
-- The shaping helper looks up literal keys, including wildcard entries.
register('get_egress_path_config', function(domain, ...)
  if domain == mesh.capture_queue then
    return kumo.make_egress_path {
      enable_tls = 'Disabled',
      enable_mta_sts = false,
      max_recipients_per_batch = 2147483647,
    }
  end
  local received = config.received[domain]
  -- The spool may still contain external deliveries from before local
  -- mode. Explicit smart hosts can be reachable even without DNS.
  if config.capture and config.capture.mode == 'local' and not received then
    return kumo.make_egress_path { skip_hosts = { '0.0.0.0/0', '::/0' } }
  end
  return shaper.get_egress_path_config(received and received.domain or domain, ...)
end)

local sign = nil
if config.dkim then
  sign = require('policy-extras.dkim_sign'):setup { config.dkim }
end

if config.listenerDomains then
  register(
    'get_listener_domain',
    require('policy-extras.listener_domains'):setup { config.listenerDomains }
  )
end

queue_helper = require('policy-extras.queue'):setup_with_options {
  file_names = { config.queues },
  invalidate_with_epoch = true,
}

local function copy(table)
  local result = {}
  for key, value in pairs(table) do
    result[key] = value
  end
  return result
end

register('init', function()
  for _, name in ipairs { 'data', 'meta' } do
    local spool = copy(config.spool)
    spool.name = name
    spool.path = string.format('%s/spool/%s', state, name)
    kumo.define_spool(spool)
  end
  local logs = copy(config.logs)
  logs.log_dir = state .. '/logs'
  kumo.configure_local_logs(logs)
  kumo.configure_accounting_db_path(state .. '/accounting.db')
  -- Administration for the loopback addresses, metrics for peers.
  kumo.start_http_listener { listen = '[::]:8000' }
  -- Each connection gets the parameters anew, but kumod reads some, as
  -- max_connections and require_proxy_protocol, only from these.
  local listener = kumo.json_load(config.listener)
  listener.listen = '[::]:25'
  kumo.start_esmtp_listener(listener)
  kumo.set_config_monitor_globs(config.monitor)
  if config.tsa then
    shaper.setup_publish()
  end
  for _, handler in ipairs(collected.init) do
    handler()
  end
end)

-- Mirror the listener's choice in connection metadata for our splitter,
-- including overrides selected by kumod for this peer and local address.
local function batch_mode(params)
  if params.batch_handling then
    params.meta = params.meta or {}
    params.meta.x_idr_batch = params.batch_handling
  end
  for _, field in ipairs { 'peer', 'via' } do
    for _, nested in pairs(params[field] or {}) do
      batch_mode(nested)
    end
  end
end

local listener_parameters = kumo.memoize(function()
  local params = kumo.json_load(config.listener)
  if config.capture then
    batch_mode(params)
  end
  params.listen = nil
  params.max_connections = nil
  return params
end, {
  name = 'idr_listener_parameters',
  ttl = '1 hour',
  capacity = 1,
  invalidate_with_epoch = true,
})
-- For the listener on port 25 only: listener is the connection's local
-- address.
register('smtp_server_get_dynamic_parameters', function(listener)
  if listener:match ':(%d+)$' ~= '25' then
    return {}
  end
  return listener_parameters()
end)

-- A client gets no STARTTLS: the mesh encrypts its connection, and the
-- listener's certificate, which may be self-signed, is for the internet.
-- HELO passes no extensions.
register('smtp_server_ehlo', function(domain, conn_meta, extensions)
  local result = nil
  if extensions and conn_meta:get_meta 'x_idr_client' then
    result = {}
    for _, extension in ipairs(extensions) do
      if extension ~= 'STARTTLS' then
        table.insert(result, extension)
      end
    end
    extensions = result
  end
  for _, handler in ipairs(collected.smtp_server_ehlo) do
    local replaced = handler(domain, conn_meta, extensions)
    if replaced ~= nil then
      result = replaced
      extensions = replaced
    end
  end
  return result
end)

-- true for an entry that names the address, '*' for the wildcard alone, under
-- which the gateway does not sign.
local function permitted(senders, address)
  local email = string.lower(address.email)
  local domain = string.lower(address.domain)
  local result = false
  for _, sender in ipairs(senders) do
    if sender == email or sender == domain then
      return true
    elseif sender == '*' then
      result = '*'
    end
  end
  return result
end

-- A temporary refusal: a client that a deployment gives a new sender before
-- the gateway retries.
local function refuse(client, what, address)
  kumo.reject(
    451,
    string.format('4.7.1 %s %s is not a sender of client %s', what, address, client)
  )
end

if collected.smtp_server_split_transaction then
  register('smtp_server_split_transaction', function(msg, conn_meta)
    local recipients = msg:recipient_list()
    -- After splitting, a blind copy can look like a separate notification.
    if has_twilio and #recipients > 1 then
      msg:set_meta('x_idr_multiple', true)
    end
    local batches
    for _, handler in ipairs(collected.smtp_server_split_transaction) do
      batches = handler(msg, conn_meta)
      if batches then
        break
      end
    end
    -- An empty split makes kumod reject DATA. Adding a copy there would
    -- accept the transaction without running any ordinary policy.
    if not config.capture or #recipients == 0 or (batches and #batches == 0) then
      return batches
    end
    if not batches then
      batches = {}
      local by_domain = conn_meta:get_meta 'x_idr_batch' == 'BatchByDomain'
      local domains = {}
      for _, recipient in ipairs(recipients) do
        if by_domain then
          local domain = string.lower(recipient.domain)
          if not domains[domain] then
            domains[domain] = {}
            table.insert(batches, domains[domain])
          end
          table.insert(domains[domain], recipient)
        else
          table.insert(batches, { recipient })
        end
      end
    end
    -- kumod processes batches in order and accepts none until all pass.
    -- Even a single recipient needs a separate, unmodified first batch.
    table.insert(batches, 1, recipients)
    conn_meta:set_meta('x_idr_capture', true)
    return batches
  end)
end

local function deliver(msg, conn_meta)
  -- The listener on [::] gives an IPv4 peer as IPv4-mapped, which SPF and
  -- iprev do not match with the peer's IPv4 records.
  local peer = msg:get_meta 'received_from' or ''
  local ipv4, port = peer:match '^%[::ffff:([%d.]+)%]:(%d+)$'
  if ipv4 then
    msg:set_meta('received_from', ipv4 .. ':' .. port)
  end
  local client = conn_meta:get_meta 'x_idr_client'
  local signed = client ~= nil
  if client then
    local entry = config.clients[client]
    if not entry then
      kumo.reject(451, '4.7.1 the client is not known')
    end
    local sender = msg:sender()
    if tostring(sender) ~= '' and not permitted(entry.senders, sender) then
      refuse(client, 'envelope sender', tostring(sender))
    end
    -- from_header reads the first From field, but DKIM signs the last.
    if #msg:get_all_named_header_values 'From' > 1 then
      kumo.reject(550, '5.6.0 multiple From headers')
    end
    local from = msg:from_header()
    for _, mailbox in ipairs(from and from.list or {}) do
      local permission = permitted(entry.senders, mailbox)
      if not permission then
        refuse(client, 'From', mailbox.email)
      end
      signed = signed and permission == true
    end
    msg:set_meta('tenant', client)
  end
  queue_helper:apply(msg)
  -- Mail for a received domain goes to its client, whatever tenant,
  -- campaign or routing domain the queue data gives.
  local recipient = msg:recipient_list()[1]
  local domain = recipient and string.lower(recipient.domain)
  local internal = domain and config.received[domain]
  if internal then
    msg:set_meta('queue', domain)
  end
  for _, handler in ipairs(collected.smtp_server_message_received) do
    handler(msg, conn_meta)
  end
  if config.capture and config.capture.mode == 'local' and not internal then
    msg:set_meta('queue', 'null')
  elseif has_twilio and not internal and config.twilio[msg:get_meta 'routing_domain'] then
    -- The operator may have changed the sender or the tenant. Authorize the
    -- final message against the original mesh peer before selecting a key.
    if not client or msg:get_meta 'tenant' ~= client then
      kumo.reject(451, '4.7.1 Twilio delivery requires the submitting mesh client as tenant')
    end
    local senders = config.clients[client].senders
    local sender = msg:sender()
    if tostring(sender) ~= '' and permitted(senders, sender) ~= true then
      refuse(client, 'envelope sender', tostring(sender))
    end
    local from = msg:from_header()
    for _, mailbox in ipairs(from and from.list or {}) do
      if permitted(senders, mailbox) ~= true then
        refuse(client, 'From', mailbox.email)
      end
    end
    twilio.accept(msg, client, config.clients[client].meshId, queue_helper)
  elseif signed and sign then
    sign(msg)
  end
end

register('smtp_server_message_received', function(msg, conn_meta)
  if config.capture and conn_meta:get_meta 'x_idr_capture' then
    conn_meta:set_meta('x_idr_capture', false)
    msg:set_meta('queue', mesh.capture_queue)
  else
    deliver(msg, conn_meta)
  end
  -- RocksDB's flush chooses fsync over fdatasync. The message flag makes
  -- kumod wait for the data and metadata writes before acknowledging DATA.
  if config.spool.flush then
    msg:set_force_sync(true)
  end
end)

-- Metrics for whoever reaches the port, which the mesh opens to peers only;
-- the rest as KumoMTA's default ACL has it.
kumo.on('get_acl_definition', function(resource)
  if
    resource == 'http_listener/*/metrics'
    or resource == 'http_listener/*/metrics.json'
  then
    return kumo.aaa.make_access_control_list {
      {
        criteria = { Identity = 'Any' },
        privilege = 'GET',
        access = 'Allow',
      },
    }
  end
end)
