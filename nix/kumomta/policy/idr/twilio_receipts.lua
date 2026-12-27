-- The spool owns delivery. This index keeps the handoff and its outcome
-- after Kumo removes the message, without keeping the address or the body.
local kumo = require 'kumo'
local sqlite = require 'sqlite'
local mod = {}
local connection

local function sql(query, ...)
  if not connection then
    connection = sqlite.open(os.getenv 'STATE_DIRECTORY' .. '/twilio.sqlite')
  end
  return connection:execute(query, ...)
end

local function init()
  local version = sql('PRAGMA user_version')[1]
  assert(version == 0 or version == 1, 'Unsupported Twilio receipt database')
  sql 'PRAGMA journal_mode=WAL'
  sql [[CREATE TABLE IF NOT EXISTS receipts (
    id TEXT PRIMARY KEY, provider TEXT NOT NULL, client TEXT NOT NULL,
    batch TEXT NOT NULL, operation TEXT, status TEXT NOT NULL,
    created INTEGER NOT NULL, updated INTEGER NOT NULL, due INTEGER)]]
  sql 'CREATE INDEX IF NOT EXISTS pending ON receipts(due) WHERE due IS NOT NULL'
  sql 'CREATE INDEX IF NOT EXISTS history ON receipts(updated)'
  sql 'CREATE INDEX IF NOT EXISTS unresolved ON receipts(status) WHERE status IN (\'unknown\',\'deferred\')'
  sql [[CREATE TABLE IF NOT EXISTS pauses (
    provider TEXT PRIMARY KEY, sid TEXT NOT NULL, status INTEGER NOT NULL, resume INTEGER NOT NULL)]]
  if version == 0 then sql 'PRAGMA user_version=1' end
end

-- A 429 or 503 also applies to messages already in other ready queues on
-- this gateway. Closing one delivery connection would leave those running.
local function retry_time(value)
  -- Round up to the first whole second outside the provider's window.
  if value:match '^%d+$' then return os.time() + tonumber(value) + 1 end
  return kumo.time.parse_rfc2822(value).unix_timestamp
end

function mod.pause(provider, account, status, after)
  local auth = status == 401
  local valid, resume = pcall(retry_time, after)
  if not valid then resume = os.time() + (auth and 60 or 1) end
  sql([[INSERT INTO pauses VALUES (?,?,?,?) ON CONFLICT(provider) DO UPDATE
    SET sid=excluded.sid, status=excluded.status, resume=excluded.resume
    WHERE pauses.resume < excluded.resume OR pauses.sid <> excluded.sid]],
    provider, account.apiKeySid, status, resume)
  return kumo.time.from_unix_timestamp(resume).rfc3339
end

local function pause(provider, account)
  local row = sql([[SELECT status,resume FROM pauses WHERE provider=? AND resume>unixepoch()
    AND (sid=? OR status IN (429,503))]], provider, account.apiKeySid)[1]
  if row and row.status then return row end
end

function mod.paused(provider, account)
  local gate = pause(provider, account)
  if gate then return kumo.time.from_unix_timestamp(gate.resume).rfc3339 end
end

function mod.blocked(provider, account)
  local gate = pause(provider, account)
  return gate and gate.status == 401
end

function mod.record(id, job)
  local status = job.state
  local due
  if status == 'sending' then
    status = 'unknown'
  elseif status == 'queued' then
    -- Kumo may expire a message on requeue without calling send again.
    status = 'deferred'
    due = kumo.time.parse_rfc3339(job.expires).unix_timestamp
  elseif status == 'accepted' then
    due = os.time() + 15
  end
  sql([[INSERT INTO receipts VALUES (?,?,?,?,?,?,unixepoch(),unixepoch(),?)
    ON CONFLICT(id) DO UPDATE SET status=excluded.status, operation=excluded.operation,
      updated=unixepoch(), due=excluded.due
    WHERE receipts.status IN ('deferred','unknown','expired') AND excluded.status<>receipts.status]],
    id, job.provider, job.client, job.batch, job.operation or '', status, due)
end

local terminal = { DELIVERED = true, OPENED = true, UNDELIVERED = true, FAILED = true, CANCELED = true }

local function refresh(http, lookup, account, provider, batch)
  local query = { tags = 'kumo_batch:' .. batch .. ';' }
  local seen = {}
  repeat
    local page = lookup(http, account, provider, query)
    if not page or not page.data then return false end
    local updates = {}
    for _, row in ipairs(page.data) do
      local tags = row.tags
      if tags and tags.kumo_batch == batch and tags.kumo_id and terminal[row.status] then
        updates[tags.kumo_id] = row.status
      end
    end
    if next(updates) then
      sql([[UPDATE receipts SET status=value, updated=unixepoch(), due=NULL
        FROM json_each(?) WHERE receipts.id=key AND provider=? AND batch=? AND status='accepted']],
        kumo.serde.json_encode(updates), provider, batch)
    end
    query.pageToken = page.pagination and page.pagination.nextPageToken
    if query.pageToken then
      if seen[query.pageToken] then return false end
      seen[query.pageToken] = true
    end
  until not query.pageToken or query.pageToken == ''
  return true
end

-- Only windows with pending handoffs need to be read. Continue checking
-- late deliveries in their original window, with a slower cadence as it ages.
local function check(http, lookup, cfg)
  if cfg.offline then return end
  local unavailable = {}
  for _, group in ipairs(sql([[SELECT provider,batch FROM receipts WHERE status='accepted' AND due<=unixepoch()
    GROUP BY provider,batch ORDER BY min(due)]])) do
    local provider = group.provider
    local account = provider and cfg.accounts[provider]
    if account and not unavailable[provider] and not mod.paused(provider, account) then
      local ok, complete = pcall(refresh, http, lookup, account, provider, group.batch)
      if ok and complete then
        sql([[UPDATE receipts SET due=unixepoch()+CASE WHEN created>unixepoch()-300 THEN 30
          WHEN created>unixepoch()-3600 THEN 300 ELSE 3600 END
          WHERE provider=? AND batch=? AND status='accepted' AND due<=unixepoch()]], provider, group.batch)
      else
        unavailable[provider] = true
      end
    end
  end
end

local function snapshot()
  local path = os.getenv 'RUNTIME_DIRECTORY' .. '/twilio.prom'
  local file <close> = assert(io.open(path .. '.tmp', 'w'))
  file:write('idr_kumomta_twilio_last_scan_seconds ', os.time(), '\n')
  for _, row in ipairs(sql([[SELECT provider,client,status,count(*) AS n FROM receipts
    WHERE status IN ('unknown','deferred') OR updated>=unixepoch()-900 GROUP BY provider,client,status]])) do
    if row.provider then
      file:write(string.format('idr_kumomta_twilio_receipts{provider="%s",client="%s",status="%s"} %d\n',
        row.provider, row.client, row.status, row.n))
    end
  end
  for _, row in ipairs(sql([[SELECT provider,status FROM pauses WHERE resume>unixepoch()]])) do
    if row.provider then
      file:write(string.format('idr_kumomta_twilio_pause{provider="%s",status="%d"} 1\n', row.provider, row.status))
    end
  end
  local age = sql [[SELECT coalesce(unixepoch()-min(due),0) FROM receipts WHERE status='accepted' AND due IS NOT NULL]]
  file:write('idr_kumomta_twilio_scan_lag_seconds ', math.max(0, age[1]), '\n')
  assert(file:flush())
  assert(os.rename(path .. '.tmp', path))
end

function mod.setup(settings, lookup)
  kumo.on('init', function()
    if not _VALIDATING_CONFIG then init() end
    kumo.spawn_task { event_name = 'idr.twilio.receipts', args = {} }
  end)
  kumo.on('idr.twilio.receipts', function()
    local http = kumo.http.build_client { single_attempt = true, timeout = '10 seconds' }
    local function tick()
      -- Twilio retains seven days of history. Never infer failure from a missing result.
      sql [[UPDATE receipts SET status='expired', updated=unixepoch(), due=NULL
        WHERE status='deferred' AND due<=unixepoch()]]
      sql [[UPDATE receipts SET status='unknown', updated=unixepoch(), due=NULL
        WHERE status='accepted' AND due IS NOT NULL AND updated<unixepoch()-604800]]
      sql 'DELETE FROM receipts WHERE updated<unixepoch()-604800'
      check(http, lookup, settings())
      snapshot()
    end
    while true do
      if not pcall(tick) then kumo.log_error 'Twilio receipt scan failed' end
      kumo.time.sleep(15)
    end
  end)
end

return mod
