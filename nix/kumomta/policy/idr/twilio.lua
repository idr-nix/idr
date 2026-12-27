-- An external SMTP recipient becomes one Twilio Email operation. The route
-- is selected at reception, before the gateway acknowledges the transaction.
local kumo = require 'kumo'
local encode = require 'idr.twilio_content'
local receipts = require 'idr.twilio_receipts'
local mod = {}
local suffix = '.idr-twilio.invalid'
local endpoint = 'https://comms.twilio.com/v1/Emails'

-- A Lua delivery session can span a config epoch and several tenants.
-- Cache only the public settings and secret paths, never the secret bytes.
local settings = kumo.memoize(function()
  local cfg = kumo.json_load(os.getenv 'IDR_KUMOMTA_CONFIG')
  return { accounts = cfg.twilio, clients = cfg.clients, offline = cfg.capture and cfg.capture.mode == 'local' or false }
end, { name = 'idr_twilio_settings', ttl = '1 minute', capacity = 1, invalidate_with_epoch = true })

local function route(client, provider)
  return client .. '.' .. provider .. suffix
end

-- A random tag groups submissions for the account's status queries without
-- disclosing application or machine names.
local batch = kumo.memoize(function()
  return kumo.uuid.new_v4().simple
end, { name = 'idr_twilio_batch', ttl = '5 minutes', capacity = 128 })

local function payload(msg, tag)
  local timer <close> = kumo.time.start_timer 'idr_twilio_convert'
  local ok, data = pcall(encode, msg, tag)
  if not ok then
    local reason = type(data) == 'table' and data.reason or 'Unsupported message format'
    kumo.reject(554, '5.6.0 Twilio Email: ' .. reason)
  end
  return data
end

function mod.accept(msg, client, mesh_id, helper)
  if msg:get_meta 'x_idr_multiple' or msg:get_meta 'queue' then
    kumo.reject(554, '5.6.0 Twilio Email requires a single recipient and no explicit queue')
  end
  local provider = msg:get_meta 'routing_domain'
  local cfg = settings()
  if cfg.offline or not cfg.accounts[provider] or receipts.blocked(provider, cfg.accounts[provider]) then
    kumo.reject(451, '4.3.0 Twilio route unavailable')
  end
  local tag = batch(provider)
  payload(msg, tag)
  local recipient = msg:recipient_list()[1]
  local params = helper:resolve_config(recipient.domain, client, msg:get_meta 'campaign')
  local age = kumo.time.parse_duration(kumo.make_queue_config(params).max_age)
  msg:set_meta('x_idr_twilio', {
    version = 1, client = client, mesh_id = mesh_id, provider = provider, batch = tag,
    expires = (kumo.time.now() + age).rfc3339, state = 'queued',
  })
  msg:set_meta('routing_domain', route(client, provider))
  msg:set_force_sync(true)
end

local function checkpoint(msg, job, state)
  job.state = state
  msg:set_meta('x_idr_twilio', job)
  -- Force-sync is an in-memory flag. A message read back from disk loses it.
  msg:set_force_sync(true)
  msg:save()
end

local function complete(msg, job)
  receipts.record(msg:id(), job)
  if job.state == 'failed' then
    kumo.reject(550, 'Twilio HTTP ' .. job.status)
  end
  return 'Twilio accepted ' .. (job.operation or 'without a readable operation ID')
end

local function operation(id)
  if type(id) == 'string' and id:match '^comms_operation_%w+$' then return id end
end

local function request(client, account, query)
  local key = kumo.secrets.load(account.apiKeySecret):gsub('[\r\n]+$', '')
  local sid = account.apiKeySid
  if account.paired then
    sid, key = key:match '^([^\r\n]+)\n([^\r\n]+)$'
  end
  if not key or key == '' then error 'Invalid Twilio API key' end
  local req = query and client:get(kumo.http.build_url(endpoint, query)) or client:post(endpoint)
  req:basic_auth(sid, key)
  req:header('Content-Type', 'application/json')
  return req, sid
end

local function send(req, phase)
  local timer <close> = kumo.time.start_timer('idr_twilio_' .. phase)
  return req:try_send()
end

local function lookup(client, account, provider, query)
  local req, sid = request(client, account, query)
  local res = send(req, 'lookup')
  if not res then return end
  local status = res:status_code()
  if status == 200 then return kumo.serde.json_parse(res:text()) end
  if status == 429 or status == 503 then
    receipts.pause(provider, sid, status, res:headers()['retry-after'])
  end
end

local function reconcile(http, account, msg, job)
  -- Absence in the listing cannot establish that a previous POST failed.
  local id = msg:id()
  local ok, page = pcall(lookup, http, account, job.provider, { tags = 'kumo_id:' .. id .. ';' })
  if ok and page and page.data and #page.data == 1 and not (page.pagination and page.pagination.nextPageToken) then
    local row = page.data[1]
    local to = row.to and (row.to.address or (row.to[1] and row.to[1].address))
    if row.tags and row.tags.kumo_id == id and to == msg:recipient_list()[1].email then
      job.operation = operation(row.operationId)
      checkpoint(msg, job, 'accepted')
      return complete(msg, job)
    end
  end
  receipts.record(id, job)
  kumo.reject(451, 'Twilio submission unconfirmed, retrying lookup only')
end

local function retry(msg, job, reason)
  checkpoint(msg, job, 'queued')
  receipts.record(msg:id(), job)
  kumo.reject(451, reason)
end

local function deliver(http, msg)
  local job = msg:get_meta 'x_idr_twilio'
  if not job or job.version ~= 1 or msg:get_meta 'routing_domain' ~= route(job.client, job.provider) then
    kumo.reject(451, 'Unknown Twilio queue binding')
  end
  if job.state == 'accepted' or job.state == 'failed' then return complete(msg, job) end
  local cfg = settings()
  local account, client = cfg.accounts[job.provider], cfg.clients[job.client]
  if cfg.offline or not account or not client or client.meshId ~= job.mesh_id then
    receipts.record(msg:id(), job)
    kumo.reject(451, 'Twilio queue binding unavailable')
  end
  local pause = receipts.paused(job.provider, account)
  if pause then
    msg:set_scheduling { first_attempt = pause, expires = job.expires }
    receipts.record(msg:id(), job)
    kumo.reject(451, 'Twilio account paused')
  end
  if job.state == 'sending' then return reconcile(http, account, msg, job) end
  if job.state ~= 'queued' then kumo.reject(451, 'Unknown Twilio submission state') end
  if kumo.time.parse_rfc3339(job.expires).elapsed.seconds >= 0 then
    receipts.record(msg:id(), job)
    kumo.reject(550, 'Twilio queue deadline passed')
  end
  local req, sid = request(http, account)
  req:body(payload(msg, job.batch))
  -- A crash after this save, including one before reading the reply, must
  -- resume with a lookup. Only a definitive refusal can unlock another POST.
  checkpoint(msg, job, 'sending')
  local response, connection_failed = send(req, 'submit')
  if connection_failed then
    retry(msg, job, 'Unable to connect to Twilio')
  end
  local status = response and response:status_code()
  if status == 202 then
    local ok, id = pcall(function() return kumo.serde.json_parse(response:text()).operationId end)
    if ok then job.operation = operation(id) end
    checkpoint(msg, job, 'accepted')
    return complete(msg, job)
  end
  if status == 429 or status == 503 or status == 401 or status == 403 or status == 404 then
    -- A forbidden sender need not affect other clients of the same account.
    if status ~= 403 and status ~= 404 then
      local resume = receipts.pause(job.provider, sid, status, response:headers()['retry-after'])
      msg:set_scheduling { first_attempt = resume, expires = job.expires }
    end
    retry(msg, job, 'Twilio HTTP ' .. status)
  end
  if status and status >= 400 and status < 500 and status ~= 408 then
    job.status = status
    checkpoint(msg, job, 'failed')
    return complete(msg, job)
  end
  -- Twilio explicitly says not to retry HTTP 500.
  return reconcile(http, account, msg, job)
end

function mod.setup(config, resolve)
  -- Claim stamped routes even after the account was removed. Never let a
  -- configuration change send these messages through SMTP or to a mesh inbox.
  kumo.on('get_queue_config', function(domain, tenant, campaign, routing)
    if routing and routing:sub(-#suffix) == suffix then
      local params = resolve(domain, tenant, campaign)
      params.protocol = { custom_lua = { constructor = 'idr.twilio' } }
      params.provider_name = routing
      return kumo.make_queue_config(params)
    end
  end)
  kumo.on('idr.twilio', function()
    local http = kumo.http.build_client { single_attempt = true }
    return {
      send = function(_, msg) return deliver(http, msg) end,
      close = function() http:close() end,
    }
  end)
  if next(config.twilio) then
    if _VALIDATING_CONFIG then
      local part = kumo.mimepart.parse 'Subject: probe\r\n\r\nbody\r\n'
      assert(part.get_child_parts, 'Twilio Email requires KumoMTA with MIME child access')
      local req = kumo.http.build_client { single_attempt = true }:post(endpoint)
      assert(req.try_send, 'Twilio Email requires KumoMTA with HTTP connection error reporting')
    end
    receipts.setup(settings, lookup)
  end
end

return mod
