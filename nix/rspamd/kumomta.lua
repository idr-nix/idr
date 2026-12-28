-- Scans each SMTP transaction with Rspamd. kumomta.nix puts this file in a
-- block of the KumoMTA policy that defines the locals url and timeout.
local kumo = require 'kumo'

local client

-- Returns Rspamd's result, or nil and the cause of the failure. The causes
-- are our own words, as KumoMTA's errors can quote the response.
local function scan(msg, conn_meta)
  client = client or kumo.http.build_client { single_attempt = true }
  local request = client:post(url)
  request:timeout(timeout)

  request:header('From', '<' .. tostring(msg:sender()) .. '>')
  for _, recipient in ipairs(msg:recipient_list()) do
    request:header('Rcpt', '<' .. tostring(recipient) .. '>')
  end
  local peer = conn_meta:get_meta 'received_from' or ''
  local ip = peer:match '^%[(.+)%]:%d+$' or peer:match '^([%d.]+):%d+$'
  if ip then
    -- The listener on [::] gives an IPv4 peer as IPv4-mapped.
    request:header('IP', ip:match '^::ffff:([%d.]+)$' or ip)
  end
  local helo = conn_meta:get_meta 'ehlo_domain'
  if helo then
    request:header('Helo', helo)
  end
  local user = conn_meta:get_meta 'authn_id'
  if user then
    request:header('User', user)
  end

  if not pcall(request.body, request, msg:get_data()) then
    return nil, 'the message is not valid UTF-8'
  end
  local response, unreachable = request:try_send()
  if not response then
    return nil, unreachable and 'no connection' or 'the request failed or timed out'
  end
  local status = response:status_code()
  if status ~= 200 then
    return nil, 'HTTP status ' .. tostring(status)
  end
  local complete, text = pcall(response.text, response)
  if not complete then
    return nil, 'the response is incomplete'
  end
  local valid, result = pcall(kumo.serde.json_parse, text)
  if not valid or type(result) ~= 'table' then
    return nil, 'the response is not a JSON object'
  end
  return result
end

kumo.on('smtp_server_data', function(msg, conn_meta)
  local result, failure = scan(msg, conn_meta)
  local action = result and result.action
  -- 'greylist' only reports that the score reached the threshold. Rspamd asks
  -- for a deferral with 'soft reject', so its own milter accepts 'greylist'.
  if action == 'greylist' then
    action = 'no action'
  end

  if action == 'reject' then
    kumo.reject(550, '5.7.1 message rejected as spam')
  elseif action == 'soft reject' then
    kumo.reject(451, '4.7.1 try again later')
  elseif action ~= 'no action' and action ~= 'add header' and action ~= 'rewrite subject' then
    kumo.log_warn('Rspamd scan failed: ' .. (failure or 'unsupported action ' .. tostring(action)))
    kumo.reject(451, '4.7.1 the message could not be scanned, try again later')
  end

  -- The sender's own X-Spam must not pass for a verdict. KumoMTA removes a
  -- header only from a header block that it can parse.
  if not pcall(msg.remove_all_named_headers, msg, 'X-Spam') then
    kumo.reject(550, '5.6.0 the message has a malformed header')
  end
  if action == 'no action' then
    return
  end
  msg:prepend_header('X-Spam', 'Yes')

  if action == 'rewrite subject' and type(result.subject) == 'string' then
    -- Unfolds the subject and leaves no line break that could start a header.
    local subject = result.subject:gsub('%c+%s*', ' ')
    if subject:find '%S' then
      msg:remove_all_named_headers 'Subject'
      msg:prepend_header('Subject', subject, true)
    end
  end
end)
