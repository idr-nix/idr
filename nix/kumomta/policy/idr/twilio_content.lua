-- Twilio composes a new message. Walk the MIME tree rather than flattening
-- it: a signed multipart or an extra alternative must not lose a part.
local kumo = require 'kumo'
local fields = { ['text/plain'] = 'text', ['text/html'] = 'html' }
local unsupported = {
  'Cc', 'Bcc', 'Reply-To', 'Sender', 'Resent-From', 'Resent-To', 'In-Reply-To',
  'References', 'DKIM-Signature', 'List-Unsubscribe', 'List-Unsubscribe-Post',
}

-- Only these diagnostics may cross the SMTP boundary. Parser errors can
-- include fragments of the body or a private header.
local function check(ok, reason)
  if not ok then error { reason = reason } end
end

local function matches(header, envelope)
  return header.user == envelope.user and header.domain:lower() == envelope.domain:lower()
end

local function single(headers, name)
  local iter = headers:iter(name)
  local first = iter()
  check(not iter(), 'Duplicate ' .. name)
  return first
end

local function literal(text)
  -- A literal in the submitting application's template can be an action
  -- to Twilio's Liquid renderer, even in an otherwise ordinary text body.
  check(utf8.len(text), 'Invalid message encoding')
  check(not text:find('{{', 1, true) and not text:find('{%', 1, true), 'Liquid delimiters in message')
  return text
end

local function parameters(header)
  local result = {}
  if header then
    for key, value in pairs(header.parameters) do result[key:lower()] = value end
  end
  return result
end

local function inspect(part)
  local h = part.headers
  single(h, 'Content-Type')
  single(h, 'Content-Disposition')
  single(h, 'Content-Transfer-Encoding')
  single(h, 'Content-ID')
  local ct, disp = h:content_type(), h:content_disposition()
  local params = parameters(ct)
  return {
    kind = ct and ct.value:lower() or 'text/plain',
    disposition = disp and disp.value:lower(),
    filename = parameters(disp).filename or params.name,
    cid = h:content_id(),
    start = params.start,
  }
end

local function attachment(part, content, related)
  local info = inspect(part)
  assert(not info.kind:match '^multipart/' and not info.kind:match '^message/')
  check(info.filename and info.filename ~= '', 'Attachment needs a filename')
  if related then
    assert(info.cid and info.disposition ~= 'attachment')
  else
    assert(not info.cid and info.disposition ~= 'inline')
  end
  content.attachments = content.attachments or {}
  table.insert(content.attachments, {
    filename = info.filename,
    contentType = info.kind,
    content = kumo.encode.base64_encode(part.body),
    cid = info.cid,
  })
end

local function body(part, content, inside)
  local info = inspect(part)
  assert(not info.disposition or info.disposition == 'inline')
  local field = fields[info.kind]
  if field then
    assert(not content[field] and not info.filename)
    content[field] = literal(part.body)
    return
  end
  local children = part:get_child_parts()
  assert(#children > 0)
  if info.kind == 'multipart/alternative' then
    for _, child in ipairs(children) do body(child, content, true) end
  elseif info.kind == 'multipart/related' then
    local root = 1
    if info.start then
      root = nil
      for i, child in ipairs(children) do
        local id = child.headers:content_id()
        if id and info.start == '<' .. id .. '>' then root = i end
      end
      assert(root)
    end
    body(children[root], content, true)
    for i, child in ipairs(children) do
      if i ~= root then attachment(child, content, true) end
    end
  elseif info.kind == 'multipart/mixed' and not inside then
    body(children[1], content, true)
    for i = 2, #children do attachment(children[i], content, false) end
  else
    check(false, 'Unsupported MIME structure')
  end
end

return function(msg, batch)
  local mime = msg:parse_mime()
  local headers = mime.headers
  for _, name in ipairs(unsupported) do
    check(not headers:get_first_named(name), 'Unsupported header ' .. name)
  end
  for _, name in ipairs { 'From', 'To', 'Subject' } do check(single(headers, name), 'Missing ' .. name) end
  local from, to = msg:from_header(), msg:to_header()
  local recipients = msg:recipient_list()
  check(#recipients == 1 and matches(to, recipients[1]), 'To must match the single recipient')
  check(tostring(msg:sender()) ~= '' and matches(from, msg:sender()), 'From must match the sender')
  local name = from.name or from.email
  check(not (from.email .. name):find '[\128-\255]', 'From must be ASCII')
  local content = { subject = literal(headers:subject()) }
  assert(content.subject ~= '')
  body(mime, content, false)
  local seen = {}
  for _, file in ipairs(content.attachments or {}) do
    if file.cid then
      assert(not seen[file.cid] and content.html and content.html:find('cid:' .. file.cid, 1, true))
      seen[file.cid] = true
    end
  end
  if not content.html then
    local escaped = content.text:gsub('&', '&amp;'):gsub('<', '&lt;'):gsub('>', '&gt;')
    content.html = '<pre>' .. escaped .. '</pre>'
  end
  local data = kumo.serde.json_encode {
    from = { address = from.email, name = name },
    to = { { address = recipients[1].email, name = to.name } },
    content = content,
    tags = { kumo_id = msg:id(), kumo_batch = batch },
  }
  check(#data <= 10000000, 'Twilio Email request exceeds 10 MB')
  return data
end
