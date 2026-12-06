local urlparse = require("socket.url")
local http = require("socket.http")
local https = require("ssl.https")
local cjson = require("cjson")

local item_dir = os.getenv("item_dir")
local warc_file_base = os.getenv("warc_file_base")
local item_map_raw = os.getenv("item_map") or "{}"
local ok_map, item_map = pcall(cjson.decode, item_map_raw)
if not ok_map or type(item_map) ~= "table" then
  item_map = {}
end

local item_type = nil
local item_value = nil
local item_name = nil

local downloaded = {}
local addedtolist = {}
local abortgrab = false
local killgrab = false
local bad_items = {}
local retry_url = false
local tries = 0

local discovered_outlinks = {}
local url_item = {}
local aborted_items = {}
local url_tries = {}

local function is_internal_host(host)
  if not host or host == "" then
    return true
  end
  host = string.lower(host)
  return host == "piapro.jp" or string.match(host, "%.piapro%.jp$")
end

local function extract_outlinks(text)
  if not text or text == "" then
    return
  end
  for u in string.gmatch(text, "https?://[^%s<>\"')%]]+") do
    u = string.gsub(u, [=[[%)%.,;:!%?'" ]+$]=], "")
    local host = string.match(u, "^https?://([^/:]+)")
    if host and not is_internal_host(host) then
      discovered_outlinks[u] = true
    end
  end
end

abort_item = function(item)
  if not item then
    item = item_name
  end
  if item then
    aborted_items[item] = true
    if item == item_name then
      abortgrab = true
    end
    if not bad_items[item] then
      io.stdout:write("Aborting item " .. tostring(item) .. ".\n")
      io.stdout:flush()
      bad_items[item] = true
    end
  end
end

read_file = function(file)
  if file then
    local f = io.open(file, "rb")
    if not f then
      return nil
    end
    local data = f:read("*all")
    f:close()
    return data
  end
  return nil
end

processed = function(url)
  return downloaded[url] or addedtolist[url] or false
end

find_item = function(url)
  local raw = item_map[url]
  if not raw and string.sub(url, 1, 12) == "item-name://" then
    raw = string.sub(url, 13)
  end
  if raw then
    local cid = string.match(raw, "^content:([A-Za-z0-9_%-]+)$")
    if cid then
      return {["type"] = "content", ["value"] = cid, ["raw"] = raw}
    end
  end
  -- See newsmth: redirect attribution must run for every URL in a batch.
  local cid = string.match(url, "^https?://[%w%-%.]*piapro%.jp/t/([A-Za-z0-9_%-]+)")
  if cid then
    return {["type"] = "content", ["value"] = cid, ["raw"] = "content:" .. cid}
  end
  return nil
end

set_item = function(url)
  if url_item[url] then
    local owner = url_item[url]
    if owner ~= item_name then
      item_name = owner
      abortgrab = (aborted_items[owner] == true)
    end
    return
  end
  local found = find_item(url)
  if found then
    item_type = found["type"]
    item_value = found["value"]
    url_item[url] = found["raw"]
    if found["raw"] ~= item_name then
      retry_url = false
      tries = 0
      item_name = found["raw"]
      abortgrab = (aborted_items[item_name] == true)
      print("Archiving item " .. item_name)
    end
  end
end

allowed = function(url, parenturl)
  if not url or string.match(url, "^mailto:") or string.match(url, "^javascript:") then
    return false
  end
  local host = string.match(url, "^https?://([^/:]+)")
  if not host then
    return false
  end
  host = string.lower(host)
  return host == "piapro.jp" or string.match(host, "%.piapro%.jp$") ~= nil
end

wget.callbacks.download_child_p = function(urlpos, parent, depth, start_url_parsed, iri, verdict, reason)
  return false
end

wget.callbacks.get_urls = function(file, url, is_css, iri)
  local urls = {}
  downloaded[url] = true
  local owner = url_item[url] or item_name
  if owner and aborted_items[owner] then
    return urls
  end

  local html = read_file(file)
  if not html or #html == 0 then
    return urls
  end

  local seen = {}
  local function queue_url(u)
    if not u or seen[u] or processed(u) then
      return
    end
    seen[u] = true
    addedtolist[u] = true
    url_item[u] = owner
    table.insert(urls, {url = u})
  end

  -- Content page (/t/<id>)
  if string.match(url, "^https?://piapro%.jp/t/[A-Za-z0-9_%-]+") then
    extract_outlinks(html)
    local og_image = string.match(html, '<meta property="og:image" content="([^"]*)"')
    if og_image and og_image ~= "" then
      if string.sub(og_image, 1, 2) == "//" then
        og_image = "https:" .. og_image
      end
      queue_url(og_image)
    end

    local avatar = string.match(html, 'contents_creator_userimg.-<img src="([^"]*)"')
    if avatar and avatar ~= "" then
      if string.sub(avatar, 1, 2) == "//" then
        avatar = "https:" .. avatar
      end
      queue_url(avatar)
    end

    local mp3 = string.match(html, '(https://cdn%.piapro%.jp/mp3_a/[^"%s]+%.mp3)')
    if mp3 then
      queue_url(mp3)
    end

    local long_src = og_image or mp3 or ""
    local long_id = string.match(long_src, "/([a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9])_%d%d%d%d%d%d%d%d%d%d%d%d%d%d")
    if long_id then
      queue_url("https://piapro.jp/content/comment_list/" .. long_id .. "/1")
    end
  end

  -- Comment list pagination (/content/comment_list/<long_id>/<page>)
  local long_id, cpage = string.match(url, "^https?://piapro%.jp/content/comment_list/([a-z0-9]+)/(%d+)$")
  if long_id and cpage then
    extract_outlinks(html)
    local p = tonumber(cpage)
    if p and p < 50 and string.find(html, 'class="comment_username"', 1, true) then
      queue_url("https://piapro.jp/content/comment_list/" .. long_id .. "/" .. tostring(p + 1))
    end
  end

  return urls
end

wget.callbacks.write_to_warc = function(url, http_stat)
  local status_code = http_stat["statcode"]
  local url_str = url["url"]
  set_item(url_str)
  local owner = url_item[url_str] or item_name
  if not owner then
    abort_item()
    return false
  end
  if aborted_items[owner] then
    return false
  end

  if status_code == 404 or status_code == 410 then
    retry_url = false
    return false
  end
  if status_code == 429 or status_code >= 500 or status_code == 0 then
    retry_url = true
    return false
  end
  if status_code ~= 200 then
    return false
  end

  if string.match(url_str, "^https?://piapro%.jp/t/") then
    local html = read_file(http_stat["local_file"]) or ""
    if string.find(html, "<title>piapro | 見つかりませんでした</title>", 1, true) then
      retry_url = false
      return false
    end
  end

  retry_url = false
  url_tries[url_str] = 0
  return true
end

wget.callbacks.httploop_result = function(url, err, http_stat)
  local status_code = http_stat["statcode"]
  local url_str = url["url"]
  if killgrab then
    return wget.actions.ABORT
  end
  if string.sub(url_str, 1, 12) == "item-name://" then
    set_item(url_str)
    return wget.actions.EXIT
  end
  set_item(url_str)
  local owner = url_item[url_str] or item_name
  if owner and aborted_items[owner] then
    abort_item(owner)
    return wget.actions.EXIT
  end
  if retry_url or status_code == 0 or status_code == 429 or status_code >= 500 then
    retry_url = false
    local t = (url_tries[url_str] or 0) + 1
    url_tries[url_str] = t
    tries = t
    if t > 5 then
      url_tries[url_str] = 0
      tries = 0
      abort_item(owner)
      return wget.actions.EXIT
    end
    local sleep_time = math.max(2, math.random(
      math.floor(math.pow(2, t - 0.5)),
      math.floor(math.pow(2, t))
    ))
    os.execute("sleep " .. sleep_time)
    return wget.actions.CONTINUE
  end
  downloaded[url_str] = true
  url_tries[url_str] = 0
  tries = 0
  return wget.actions.NOTHING
end

wget.callbacks.finish = function(start_time, end_time, wall_time, numurls, total_downloaded_bytes, total_multi_items)
  local bad_items_file = item_dir .. "/" .. warc_file_base .. "_bad-items.txt"
  local f = io.open(bad_items_file, "w")
  if f then
    for k, _ in pairs(bad_items) do
      f:write(k .. "\n")
    end
    f:close()
  end

  local urls_key = os.getenv("PIA_URLS_BACKFEED_KEY")
  if urls_key and urls_key ~= "" then
    local payload = nil
    local count = 0
    for item, _ in pairs(discovered_outlinks) do
      payload = payload and (payload .. "\0" .. item) or item
      count = count + 1
      if count == 1000 then
        https.request("https://legacy-api.arpa.li/backfeed/legacy/" .. urls_key, payload .. "\0")
        payload = nil
        count = 0
      end
    end
    if payload then
      https.request("https://legacy-api.arpa.li/backfeed/legacy/" .. urls_key, payload .. "\0")
    end
  end
end

wget.callbacks.before_exit = function(exit_status, exit_status_string)
  if killgrab then
    return wget.exits.IO_FAIL
  end
  return exit_status
end
