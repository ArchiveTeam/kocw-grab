local urlparse = require("socket.url")
local https = require("ssl.https")
local cjson = require("cjson")
local cjson_safe = require("cjson.safe")
local utf8 = require("utf8")
local zlib = require("zlib")
local html_entities = require("htmlEntities")

cjson_safe.decode_array_with_array_mt(true)

local item_dir = os.getenv("item_dir")
local warc_file_base = os.getenv("warc_file_base")
local item_type = nil
local item_name = nil
local item_value = nil

local url_count = 0
local tries = 0
local downloaded = {}
local addedtolist = {}
local abortgrab = false
local killgrab = false
local logged_response = false
local status_code = 0
local content_type = ""

local discovered_outlinks = {}
local discovered_items = {
  ["course"]={},
  ["lecture"]={},
  ["lookup"]={},
  ["url"]={}
}
local discovered_kinxcdn = {}
local discovered_lowpriority = {}
local bad_items = {}
local ids = {}

local retry_url = false
local context = {}

local item_patterns = {
  ["^http://www%.kocw%.net/home/search/searchLectureLoc%.do%?lectureId=([0-9]+)$"] = "lookup",
  ["^http://www%.kocw%.net/home/search/kemView%.do%?kemId=([0-9]+)$"] = "course",
  ["^http://www%.kocw%.net/home/search/kemView%.do%?kemId=([0-9]+)&lid=([0-9]+)$"] = "lecture",
  ["^(https?://kocw%.net/.*)$"] = "url",
  ["^(https?://[a-zA-Z0-9%.%-]+%.kocw%.net/.*)$"] = "url",
  ["^(http://vod3%.kocw%.net:1935/kocw/mp4:media/.+%.mp4/.*)$"] = "url",
  ["^(https?://kocw%.or%.kr/.*)$"] = "url",
  ["^(https?://[a-zA-Z0-9%.%-]+%.kocw%.or%.kr/.*)$"] = "url",
  ["^(https?://kocw%-n%.xcache%.kinxcdn%.com/.*)$"] = "url",
  ["^(https?://kocw%.xcache%.kinxcdn%.com/.*)$"] = "url",
  ["^(https?://koer%.xcache%.kinxcdn%.com/v/.*)$"] = "url",
  ["^(https?://kocw%-n%.xst%.kinxcdn%.com/.*)$"] = "url",
  ["^(https?://kocw%.xst%.kinxcdn%.com/.*)$"] = "url",
  ["^(https?://koer%.xst%.kinxcdn%.com/koer/_definst_/mp4:v/.*)$"] = "url",
}

abort_item = function(item)
  abortgrab = true
  if not item then
    item = item_name
  end
  if not bad_items[item] then
    io.stdout:write("Aborting item " .. item .. ".\n")
    io.stdout:flush()
    bad_items[item] = true
  end
end

kill_grab = function(item)
  io.stdout:write("Aborting crawling.\n")
  io.stdout:flush()
  killgrab = true
end

read_file = function(file)
  if file then
    local f = assert(io.open(file, "rb"))
    local body = f:read("*all")
    f:close()
    return body
  else
    return ""
  end
end

processed = function(url)
  if downloaded[url] or addedtolist[url] then
    return true
  end
  return false
end

discover_item = function(target, item)
  if item ~= item_name and not target[item] then
    target[item] = true
    return true
  end
  return false
end

percent_encode_url = function(newurl)
  newurl = string.gsub(newurl, "(.)", function(c)
    local b = string.byte(c)
    if b < 32 or b > 126 then
      return string.format("%%%02X", b)
    end
    return c
  end)
  return newurl
end

find_item = function(url)
  local found = nil
  for pattern, type_ in pairs(item_patterns) do
    local value, lecture_id = string.match(url, pattern)
    if value then
      if lecture_id then
        value = value .. ":" .. lecture_id
      end
      found = {
        ["value"]=value,
        ["type"]=type_
      }
      if type_ ~= "url" then
        return found
      end
    end
  end
  return found
end

set_item = function(url)
  if ids[url] then
    return nil
  end
  local found = find_item(url)
  if found then
    local new_item_type = found["type"]
    local new_item_value = found["value"]
    local new_item_name = new_item_type .. ":" .. new_item_value
    if new_item_name ~= item_name then
      ids = {}
      addedtolist = {}
      context = {["entry_url"]=url}
      item_value = new_item_value
      item_type = new_item_type
      ids[url] = true
      abortgrab = false
      tries = 0
      retry_url = false
      item_name = new_item_name
      print("Archiving item " .. item_name)
    end
  end
end

allowed = function(url, parent)
  local lower = string.lower(url)
  if ids[url] ~= nil then
    return ids[url]
  end

  local host = string.match(lower, "^https?://([^/%?]+)/")
  if not host then
    return false
  end

  for _, pattern in pairs({
    "^https?://[^/]+/home/[^%?]*login[a-z]*%.do",
    "^https?://[^/]+/home/logout%.do",
    "^https?://[^/]+/home/mylist/",
    "^https?://[^/]+/home/m/mylist/",
    "^https?://[^/]+/home/curation/myclip%.do",
    "^https?://[^/]+/home/ocn/myocn",
    "^https?://[^/]+/home/enrolment/myenrolment%.do",
    "^https?://[^/]+/home/enrolment/certificatespdf%.do",
    "^https?://[^/]+/home/enrolment/checkcertificatesqr%.do",
    "^https?://[^/]+/home/[^%?]*/create[a-z]+%.do",
    "^https?://[^/]+/home/[^%?]*/update[a-z]+%.do",
    "^https?://[^/]+/home/[^%?]*/delete[a-z]+%.do",
    "^https?://[^/]+/home/courseware/regrecommendcourseware%.do",
    "^https?://[^/]+/home/search/searchlectureloc%.do$",
    "^https?://[^/]+/home/search/searchcomment%.do$",
    "^https?://[^/]+/home/search/searchviewcount%.do$",
    "^https?://[^/]+/home/search/relatesearch%.do$",
    "^https?://[^/]+/home/special/lectures%.do$",
    "^https?://www%.kocw%.net/home/dcoll/lectures4dcoll%.do$",
    "^https?://www%.kocw%.net/home/dcoll/dcollcourseinfolist%.do$",
    "^https?://www%.kocw%.net/home/search/majorcourses/lev%.do$",
    "^https?://www%.kocw%.net/home/special/themecourses/lev%.do$",
    "^https?://www%.kocw%.net/home/enrolment/enrolmentlev%.do$",
    "^https?://www%.kocw%.net/home/kocwstatisticsexcel%.do$",
    "^https?://www%.kocw%.net/home/[^%?]+%.do%?[a-z]+=$",
    "^https?://www%.kocw%.net/share/detailview%.do%?type=$",
    "^https?://[^/]+/home/vod%.do$",
    "^https?://[^/]*googletagmanager%.com/",
    "^https?://[^/]*facebook%.com/sharer/"
  }) do
    if string.match(lower, pattern) then
      return false
    end
  end

  local found = find_item(url)
  if found then
    local new_item = found["type"] .. ":" .. found["value"]
    if new_item ~= item_name then
      local target = discovered_items[found["type"]]
      if found["type"] == "lecture" then
        local lecture_id = string.match(found["value"], ":([0-9]+)$")
        discover_item(discovered_items["lookup"], "lookup:" .. lecture_id)
      elseif string.match(lower, "%.mp4/[^/]+%.m3u8$")
        or string.match(lower, "%.mp4/[^/]+%.mpd$") then
        target = discovered_lowpriority
      elseif found["type"] == "url" and string.match(host, "%.kinxcdn%.com$") then
        target = discovered_kinxcdn
      end
      discover_item(target, percent_encode_url(new_item))
      return false
    end
    return true
  end

  if not (
    string.match(host, "^.*kocw%.net")
    or string.match(host, "^.*kocw%.or%.kr")
    or string.match(host, "^.*kinxcdn%.com")
  ) then
    discover_item(discovered_outlinks, string.match(percent_encode_url(url), "^([^%s]+)"))
  end

  return false
end

wget.callbacks.download_child_p = function(urlpos, parent, depth, start_url_parsed, iri, verdict, reason)
  return false
end

decode_codepoint = function(newurl)
  newurl = string.gsub(
    newurl, "\\[uU]([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])",
    function(s)
      return utf8.char(tonumber(s, 16))
    end
  )
  return newurl
end

local function fix_case(newurl)
  newurl = string.match(newurl, "^[^#]*")
  local a, b = string.match(newurl, "^(https?://[^/%?]+)(.*)$")
  if not a then
    return newurl
  end
  if not string.match(b, "^/") then
    b = "/" .. b
  end
  a = string.gsub(string.lower(a), "^(http://[^/]+):80$", "%1")
  a = string.gsub(a, "^(https://[^/]+):443$", "%1")
  return a .. b
end

local function catalogue_fields(url)
  local path = string.match(url, "^https?://www%.kocw%.net/home/([^%?]+)%?taxonCode=")
  if path == "search/majorCourses/lev.do" then
    return "subjCourseList", "subjTotalCount", "num"
  elseif path == "special/themeCourses/lev.do"
    or path == "enrolment/enrolmentLev.do" then
    return "levCourseList", "totalCount", "rn"
  end
  return nil
end

local function statistics_period(html)
  local year = string.match(html, "id=\"staY\".-<option value=\"([0-9][0-9][0-9][0-9])\" selected")
  local month = string.match(html, "id=\"staM\".-<option value=\"([0-9][0-9])\" selected")
  return year, month
end

local function vod_url(body)
  local url = string.match(body, "^%s*(https?://[^/%s]+/[^%?#]+%.mp4)%s*$")
  if url then
    body = string.gsub(url, " ", "%%20")
  end
  return string.match(body, "^%s*(https?://[^/%s]+/[^<>%s]+)%s*$")
end

wget.callbacks.get_urls = function(file, url, is_css, iri)
  local urls = {}
  local html = nil

  downloaded[url] = true

  if abortgrab then
    return {}
  end

  local function check(newurl, body_data, in_item)
    if not newurl then
      newurl = ""
    end
    newurl = html_entities.decode(decode_codepoint(newurl))
    newurl = string.gsub(newurl, "\\/", "/")
    newurl = string.match(newurl, "^%s*(.-)%s*$")
    local url = fix_case(newurl)
    if not string.match(url, "^https?://")
      or string.match(url, "[%s\\\"<>]") then
      return nil
    end
    local url_ = url
    while string.match(url_, "&amp;") do
      url_ = string.gsub(url_, "&amp;", "&")
    end
    if body_data or in_item then
      ids[url_] = true
    end
    local key = (body_data and "POST" or "GET") .. "\0" .. url_ .. "\0" .. (body_data or "")
    if not processed(key)
      and (
        body_data
        or not processed(url_)
      )
      and allowed(url_) then
      local url_data = {
        url=url_,
        headers={}
      }
      if body_data then
        url_data["body_data"] = body_data
        url_data["method"] = "POST"
        url_data["headers"]["Content-Type"]="application/x-www-form-urlencoded"
        if not string.match(url_, "/home/kocwStatisticsExcel%.do$") then
          url_data["headers"]["X-Requested-With"]="XMLHttpRequest"
        end
        url_data["headers"]["Origin"]=string.match(context["entry_url"], "^(https?://[^/]+)")
        url_data["headers"]["Referer"]=context["entry_url"]
        url_data["headers"]["Accept"]="*/*"
      end
      table.insert(urls, url_data)
      addedtolist[key] = true
      addedtolist[url_] = true
      addedtolist[url] = true
      return true
    end
  end

  local function checknewurl(newurl)
    if not newurl then
      newurl = ""
    end
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    if string.match(newurl, "^https?:////") then
      newurl = string.gsub(newurl, ":////", "://")
      check(newurl)
    elseif string.match(newurl, "^https?://") then
      check(newurl)
    elseif string.match(newurl, "^https?:\\/\\?/") then
      newurl = string.gsub(newurl, "\\", "")
      check(newurl)
    elseif string.match(newurl, "^\\/\\/") then
      newurl = string.gsub(newurl, "\\", "")
      checknewurl(newurl)
    elseif string.match(newurl, "^//") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^\\/") then
      newurl = string.gsub(newurl, "\\", "")
      checknewurl(newurl)
    elseif string.match(newurl, "^/") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^%.%./") then
      if string.match(url, "^https?://[^/]+/[^/]+/") then
        check(urlparse.absolute(url, newurl))
      else
        checknewurl(string.match(newurl, "^%.%.(/.+)$"))
      end
    elseif string.match(newurl, "^%./") then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function checknewshorturl(newurl)
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    newurl = string.gsub(newurl, " ", "%%20")
    if string.match(newurl, "^%?") then
      check(urlparse.absolute(url, newurl))
    elseif not (
      string.match(newurl, "^https?:\\?/\\?//?/?")
      or string.match(newurl, "^[/\\]")
      or string.match(newurl, "^%./")
      or string.match(newurl, "^[jJ]ava[sS]cript:")
      or string.match(newurl, "^[mM]ail[tT]o:")
      or string.match(newurl, "^vine:")
      or string.match(newurl, "^android%-app:")
      or string.match(newurl, "^ios%-app:")
      or string.match(newurl, "^data:")
      or string.match(newurl, "^irc:")
      or string.match(newurl, "^%${")
    ) then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function form_encode(value)
    value = string.gsub(value, "([^a-zA-Z0-9%-%._!~%*'%(%)])", function(c)
      return string.format("%%%02X", string.byte(c))
    end)
    value = string.gsub(value, "%%20", "+")
    return value
  end

  local function check_streams(mp4)
    local scheme, host, path = string.match(mp4, "^(https?://)([^/]+)%.xcache%.kinxcdn%.com/([^%?]+%.mp4)$")
    local stream = nil
    if host == "kocw-n"
      or host == "kocw"
      or (
        host == "koer"
        and string.match(path, "^v/")
      ) then
      stream = scheme .. host .. ".xst.kinxcdn.com/" .. host .. "/_definst_/mp4:" .. path
    else
      path = string.match(mp4, "^https?://vod3%.kocw%.net/(media/[^%?]+%.mp4)$")
      if not path then
        return nil
      end
      stream = "http://vod3.kocw.net:1935/kocw/mp4:" .. path
    end
    check(stream .. "/playlist.m3u8")
    check(stream .. "/manifest.mpd")
    return nil
  end

  local function check_pages(total, size)
    if string.match(url, "[%?&]page=1&") then
      for page = 2, math.ceil(total / size) do
        local newurl = string.gsub(url, "page=1&", "page=" .. tostring(page) .. "&", 1)
        check(newurl)
      end
    end
    return nil
  end

  local function numbers(number, limit, all)
    if number == "" then
      return {""}
    end
    local first = tonumber(number)
    local last = math.min(first + 1, limit)
    if all then
      first = math.min(first, 1)
    end
    local result = {}
    for n = first, last do
      local num = tostring(n)
      repeat
        table.insert(result, num)
        num = "0" .. num
      until string.len(num) > string.len(number)
    end
    return result
  end

  local function numbered_file(location, newurls, single_numbers)
    local base, number, separator, part, extension = string.match(location, "^(https?://[^%?%s]+/)([0-9]+)([%-_]?)([0-9]*)%.([a-z0-9]+)$")
    if not base
      or string.len(number) > 3
      or string.len(part) > 2
      or (extension ~= "mp4" and extension ~= "pdf")
      or (separator ~= "" and part == "") then
      return nil
    end
    if not (
      string.match(base, "^https?://kocw[^/]*%.xcache%.kinxcdn%.com/v/lec/")
      or string.match(base, "^https?://kocw[^/]*%.xcache%.kinxcdn%.com/+data/")
      or string.match(base, "^https?://vod3%.kocw%.net/media/v/lec/")
      or string.match(base, "^https?://contents2?%.kocw%.or%.kr/")
    ) then
      return nil
    end

    local full_range = newurls ~= nil
    local lesson_number = tonumber(number)
    local part_number = tonumber(part)
    if full_range and part_number then
      local key = base .. number .. separator .. extension
      if part_number ~= 1 then
        single_numbers[key] = false
      elseif single_numbers[key] ~= false then
        single_numbers[key] = base .. number .. "." .. extension
      end
    end

    local lessons = numbers(number, 999, full_range)
    local parts = numbers(part, 99, full_range)
    for _, n in ipairs(lessons) do
      for _, p in ipairs(parts) do
        local newurl = base .. n .. separator .. p .. "." .. extension
        if full_range then
          newurls[newurl] = true
        elseif tonumber(n) == lesson_number or tonumber(p) == part_number then
          check(newurl)
        end
      end
    end
    return nil
  end

  if allowed(url) and status_code < 300 then
    local filename_pattern = "[a-zA-Z0-9_%./%-]+%.[a-zA-Z][a-zA-Z0-9][a-zA-Z0-9][a-zA-Z0-9]?"
    local stream_base, extension = string.match(url, "^(.-%.mp4/)[^/]*%.([a-z0-9]+)$")
    if stream_base
      and (
        string.match(url, "^https?://[^/]+%.xst%.kinxcdn%.com/")
        or string.match(url, "^http://vod3%.kocw%.net:1935/kocw/mp4:media/")
      )
      and (
        extension == "m3u8"
        or extension == "mpd"
      ) then

      local function check_stream(path)
        local newurl = urlparse.absolute(url, path)
        local in_item = string.sub(newurl, 1, string.len(stream_base)) == stream_base
        check(newurl, nil, in_item)
        return nil
      end

      local manifest = read_file(file)
      if extension == "m3u8" then
        for line in string.gmatch(manifest, "([^\r\n]+)") do
          if not string.match(line, "^#") then
            check_stream(line)
          else
            for uri in string.gmatch(line, "URI=\"([^\"]+)\"") do
              check_stream(uri)
            end
          end
        end
      else
        if string.match(url, "/manifest%.mpd$") then
          for location in string.gmatch(manifest, "<Location>([^<]+)</Location>") do
            check_stream(location)
          end
        end
        for adaptation in string.gmatch(manifest, "<AdaptationSet[^>]*>(.-)</AdaptationSet>") do
          local template = string.match(adaptation, "<SegmentTemplate%s+([^>]+)>")
          local initialization = string.match(template, "initialization=\"([^\"]+)\"")
          local media = string.match(template, "media=\"([^\"]+)\"")
          for id in string.gmatch(adaptation, "<Representation%s+[^>]-id=\"([^\"]+)\"") do
            local newurl = string.gsub(initialization, "%$RepresentationID%$", id)
            check_stream(newurl)
            local segment = string.gsub(media, "%$RepresentationID%$", id)
            local time = 0
            for attributes in string.gmatch(adaptation, "<S%s+([^>]+)/>") do
              local d = tonumber(string.match(attributes, "d=\"([0-9]+)\""))
              local r = tonumber(string.match(attributes, "r=\"([0-9]+)\"")) or 0
              time = tonumber(string.match(attributes, "t=\"([0-9]+)\"")) or time
              for i = 0, r do
                newurl = string.gsub(segment, "%$Time%$", tostring(time))
                check_stream(newurl)
                time = time + d
              end
            end
          end
        end
      end
    elseif string.match(url, "/bufs/[^/]+/[0-9]+/swf/[^/]+%.swf$") then
      local swf = read_file(file)
      if string.match(swf, "^CWS") then
        local data, complete = zlib.inflate()(string.sub(swf, 9))
        if not complete then
          return urls
        end
        swf = data
      end
      local pattern = "^" .. filename_pattern .. "$"
      for filename in string.gmatch(swf, "([\1-\255]+)") do
        if string.match(filename, pattern) then
          checknewshorturl("../" .. filename)
        end
      end
      return urls
    elseif string.match(url, "/contents/media_files/media/[^/]+%.m4a$") then
      return urls
    elseif item_type ~= "url"
      or string.match(url, "/output%.asx$")
      or string.match(url, "/imsmanifest%.xml$")
      or string.match(url, "/data/toclist%.xml$")
      or string.match(url, "/html/cpz%.xml$")
      or string.match(content_type, "^text/")
      or string.match(content_type, "javascript")
      or string.match(content_type, "json")
      or string.match(content_type, "[/%+]xml") then
      html = read_file(file)
    end

    local mp4_loc = nil
    if url == context["entry_url"]
      and (
        item_type == "course"
        or item_type == "lecture"
      ) then
      local og_url = string.match(html, "property=\"og:url\" content=\"(http://www%.kocw%.net/home/cview%.do%?cid=[0-9a-fA-F]+)\"")
      if og_url then
        ids[og_url] = item_type == "course"
        check(og_url)
      end
      if item_type == "course" then
        if not string.match(html, "/res/caption/") then
          context["players"] = {}
        end
        local title, keyword, kem_id, if_ = string.match(html, "title%s*:%s*\"(.-)\",%s*keyword%s*:%s*\"(.-)\",%s*kemId%s*:%s*\"([0-9]+)\",%s*if%s*:%s*\"([^\"]*)\"")
        local body_data = "title=" .. form_encode(title)
          .. "&keyword=" .. form_encode(keyword)
          .. "&kemId=" .. kem_id
          .. "&if=" .. form_encode(if_)
        check("http://www.kocw.net/home/search/relateSearch.do", body_data)
        check("http://www.kocw.net/home/search/searchViewCount.do", "kemId=" .. item_value)
        check("http://www.kocw.net/home/search/searchComment.do", "kemId=" .. item_value)
        check("http://www.kocw.net/home/special/lectures.do", "kemId=" .. item_value)
      else
        local kem_id, lecture_id = string.match(item_value, "^([0-9]+):([0-9]+)$")
        check("http://www.kocw.net/home/search/kemView.do?kemId=" .. kem_id)
        check("http://www.kocw.net/home/search/searchLectureLoc.do", "lectureId=" .. lecture_id)
      end
      mp4_loc = string.match(html, "var currentVUrl = \"([^\"]+)\"")
    elseif url == "http://www.kocw.net/home/search/searchViewCount.do"
      and context["players"] then
      local row = cjson.decode(html)[1]["viewCounts"][1]
      if row
        and (
          row["ai_cap_cnt"] > 0
          or row["ai_cap_c_cnt"] > 0
        ) then
        for _, lecture_id in ipairs(context["players"]) do
          check("http://kocw-n.xcache.kinxcdn.com/res/caption/vtt/" .. item_value .. "/" .. lecture_id .. ".vtt")
        end
      end
    elseif url == "http://www.kocw.net/home/special/lectures.do" then
      local newurls = {}
      local single_numbers = {}
      for _, lecture in ipairs(cjson.decode(html)[1]["lectures"]) do
        check("http://www.kocw.net/home/search/kemView.do?kemId=" .. item_value .. "&lid=" .. lecture["id"])
        local location = lecture["location"]
        if type(location) == "string" then
          location = string.match(location, "^%s*(.-)%s*$")
          location = string.gsub(location, "^%[vod%]%[4%]/v/lec/", "http://kocw-n.xcache.kinxcdn.com/v/lec/")
          location = string.gsub(location, "^%[vod%]/v/lec/", "http://vod3.kocw.net/media/v/lec/")
          location = string.match(location, "^[^#]*")
          numbered_file(location, newurls, single_numbers)
        end
      end
      for _, newurl in pairs(single_numbers) do
        if newurl then
          newurls[newurl] = true
        end
      end
      for newurl in pairs(newurls) do
        check(newurl)
      end
    elseif url == "http://www.kocw.net/home/search/searchLectureLoc.do"
      or (
        item_type == "lookup"
        and url == context["entry_url"]
      ) then
      local record = cjson.decode(html)[1]
      if record["isKmp4"] == 1 then
        mp4_loc = record["mp4Loc"]
      end
    elseif url == "http://www.kocw.net/home/vod.do" then
      html = string.match(vod_url(html), "^[^#]*")
      check(html)
      check_streams(html)
    elseif item_type == "url" and url == context["entry_url"] then
      if string.match(url, "%.mp4$") then
        check_streams(url)
      elseif string.match(url, "/contents/media_root%.xml$") then
        checknewshorturl("../default.htm")
        checknewshorturl("web_files/ssproject.xml")
      elseif string.match(url, "/common/scripts/presto%.js$") then
        checknewshorturl("../../default.htm")
        checknewshorturl("../../imsmanifest.xml")
      elseif string.match(url, "/playerInfo%.xml$") then
        checknewshorturl("index.html")
      end
      numbered_file(url)
    end

    if mp4_loc then
      mp4_loc = string.gsub(mp4_loc, "%+", "%%2B")
      check("http://www.kocw.net/home/vod.do", "l=" .. form_encode(mp4_loc) .. "&t=m")
    end

    local path = html and string.match(url, "^https?://www%.kocw%.net/home/([^%?]*)")
    if path then
      local rows, total = catalogue_fields(url)
      if rows then
        local data = cjson.decode(html)[1]
        check_pages(data[total], tonumber(string.match(url, "&pageSize=([0-9]+)")) or 10)
        for _, courses in ipairs({data[rows], data["levPopularList"]}) do
          for _, course in ipairs(courses) do
            check("http://www.kocw.net/home/search/kemView.do?kemId=" .. tostring(course["kemId"]))
          end
        end
        html = string.gsub(html, "(\"thumbnailPath\"%s*:%s*\")/common/", "%1/home/common/")
      elseif path == "search/majorCourses.do" then
        for taxon_code in string.gmatch(html, "f_searchLev%('([0-9][0-9])'%)") do
          check(
            "https://www.kocw.net/home/search/majorCourses/lev.do"
            .. "?taxonCode=" .. taxon_code
            .. "&sortOption=created_date_desc"
            .. "&page=1"
            .. "&pageSize=200"
          )
        end
      elseif path == "special/themeCourses.do"
        or path == "enrolment/enrolmentList.do" then
        for taxon_code in string.gmatch(html, "javascript:f_searchLev%('([0-9]+)'%)") do
          if string.match(taxon_code, "^90") then
            check(
              "https://www.kocw.net/home/enrolment/enrolmentLev.do"
              .. "?taxonCode=" .. taxon_code
              .. "&sortOption=created_date_desc"
              .. "&strCourse="
              .. "&page=1"
              .. "&pageSize=200"
            )
          elseif string.match(taxon_code, "^99") then
            check("http://www.kocw.net/home/special/themeCourses.do?taxonCode=" .. taxon_code .. "&m=p")
          else
            local pop = "y"
            if string.match(taxon_code, "^1[1234578]") then
              pop = "n"
            end
            check(
              "https://www.kocw.net/home/special/themeCourses/lev.do"
              .. "?taxonCode=" .. taxon_code
              .. "&sortOption=created_date_desc"
              .. "&page=1"
              .. "&pageSize=200"
              .. "&pop=" .. pop
              .. "&ft="
            )
          end
        end
      elseif path == "search/univCoursesAll.do"
        or path == "search/orgCoursesAll.do" then
        for kem_id in string.gmatch(html, "f_mylist%(this,%s*([0-9]+),") do
          check("http://www.kocw.net/home/search/kemView.do?kemId=" .. kem_id)
        end
      elseif path == "dcoll/dcollCourseInfo.do" then
        check(
          "http://www.kocw.net/home/dcoll/dcollCourseInfoList.do"
          .. "?page=1"
          .. "&orderBy=5"
          .. "&orderDesc=1"
          .. "&searchYear="
          .. "&searchTerm="
          .. "&searchTaxonId="
          .. "&dispType=1"
          .. "&deleteUnivId="
          .. "&deleteTaxonId="
        )
      elseif path == "dcoll/dcollCourseInfoList.do" then
        check_pages(tonumber(string.match(html, "<strong class=\"orange\">%s*([0-9]+)")), 30)
      elseif path == "dcoll/dcollDetailCourse.do" then
        local kem_id = string.match(url, "[%?&]kemId=([0-9]+)")
        if kem_id then
          check("http://www.kocw.net/home/dcoll/lectures4dcoll.do", "kemId=" .. kem_id)
        end
      elseif path == "dcoll/lectures4dcoll.do" then
        for _, lecture in ipairs(cjson.decode(html)[1]["lectures"]) do
          check("http://www.kocw.net/home/search/searchLectureLoc.do?lectureId=" .. lecture["id"])
        end
      elseif string.match(url, "/home/kocwStatistics%.do%?statType=5$") then
        local year, month = statistics_period(html)
        local body_data = "statType=5"
          .. "&staY=" .. year
          .. "&staM=" .. month
        check(urlparse.absolute(url, "kocwStatisticsExcel.do"), body_data)
      elseif string.match(url, "/home/kocwStatistics%.do%?statType=6$") then
        check(urlparse.absolute(url, "kocwStatisticsExcel.do"), "statType=6")
      end

      for base, number in string.gmatch(html, "(https?://kocw%-n%.xcache%.kinxcdn%.com/res/caption/vtt/[0-9]+/[0-9]+)_([0-9][0-9]?)%.vtt") do
        check(base .. ".vtt")
        for _, n in ipairs(numbers(number, 99, true)) do
          check(base .. "_" .. n .. ".vtt")
        end
      end
      for _, name in pairs({"f_play", "f_vewLec", "f_openLecture"}) do
        for kem_id, lecture_id in string.gmatch(html, name .. "%('[^']*','([0-9]+)','([0-9]+)'") do
          check("http://www.kocw.net/home/search/kemView.do?kemId=" .. kem_id .. "&lid=" .. lecture_id)
          if context["players"]
            and url == context["entry_url"]
            and name == "f_play"
            and kem_id == item_value then
            table.insert(context["players"], lecture_id)
          end
        end
      end
      for _, name in pairs({"f_openLecture", "f_openLecture_fb", "f_mv_source"}) do
        for kem_id, lecture_id in string.gmatch(html, name .. "%('([0-9]+)','([0-9]+)'") do
          check("http://www.kocw.net/home/search/kemView.do?kemId=" .. kem_id .. "&lid=" .. lecture_id)
        end
      end
      for lid in string.gmatch(html, "f_mv_url%('([a-zA-Z0-9]+)'%)") do
        check("http://www.kocw.net/home/cview.do?lid=" .. lid)
      end
      for kem_id in string.gmatch(html, "/home/search/kemView%.do%?kemId=([0-9]+)&") do
        check("http://www.kocw.net/home/search/kemView.do?kemId=" .. kem_id)
      end
    end

    if html and item_type == "url" then
      if string.match(url, "/index%.html?$")
        and string.match(html, "showFlash%(\"viewer%.swf\"") then
        checknewshorturl("viewer.swf")
        checknewshorturl("imsmanifest.xml")
      elseif string.match(url, "/scorm2004/imsmanifest%.xml$")
        and string.match(html, "identifier=\"Adobe_Presenter_Quiz_ID\"") then
        html = string.gsub(html, "<file href=\"", "<file href=\"../")
      elseif string.match(url, "/imsmanifest%.xml$") then
        for location in string.gmatch(html, "<adlcp:location>([^<]+)</adlcp:location>") do
          check(urlparse.absolute(url, location))
        end
      elseif string.match(url, "/default%.html?$")
        and string.match(html, "Xinics%.SLProject%.Player") then
        checknewshorturl("viewer_files.xap")
        checknewshorturl("contents/media_root.xml")
        checknewshorturl("contents/web_files/aggregation.xml")
        checknewshorturl("contents/web_files/ssproject.xml")
      elseif string.match(url, "/contents/web_files/[^/]+%.xml$") then
        for _, pattern in pairs({
          "<toc_list source=\"([^\"]+)\"",
          " unit_uri=\"([^\"]+)\"",
          "<unit_meta path=\"([^\"]+)\"",
          "<thumbnail>([^<]+)</thumbnail>"
        }) do
          for filename in string.gmatch(html, pattern) do
            checknewshorturl(filename)
          end
        end
        for name, uri in string.gmatch(html, "<part name=\"([^\"]+)\" uri=\"([^\"]+)\"") do
          if name == "MediaUri" then
            checknewshorturl("../media_files/media/" .. uri)
          elseif name ~= "ScaResourceUri" then
            checknewshorturl(uri)
          end
        end
        for filename in string.gmatch(html, "<ppt_source filename=\"([^\"]+)\"") do
          checknewshorturl("ppt_files/" .. filename)
        end
        for _, pattern in pairs({
          "<slide source=\"([^\"]+)\"",
          "<resource type=\"ppt\" location=\"([^\"]+)\""
        }) do
          for slide in string.gmatch(html, pattern) do
            checknewshorturl("slides/" .. slide .. ".zip")
          end
        end
        for thumbnail in string.gmatch(html, " thumbnail=\"([^\"]+)\"") do
          checknewshorturl("slides/" .. thumbnail)
        end
      elseif string.match(url, "/contents/web_files/optional/navigation_thumbnail_[^/]+%.xml$") then
        for source in string.gmatch(html, "<thumbnail [^>]-source=\"([^\"]+)\"") do
          checknewshorturl("../" .. source)
        end
      elseif string.match(url, "/default%.html?$")
        and string.match(html, "common/scripts/presto%.js") then
        checknewshorturl("imsmanifest.xml")
        checknewshorturl("data/toclist.xml")
        checknewshorturl("data/output.est")
        checknewshorturl("html/cpz.xml")
        checknewshorturl("viewer/uiconfig.xml")
        for video_url in string.gmatch(html, "VideoUrl%s*=%s*\"([^\"]+)\"") do
          check(urlparse.absolute(url, video_url))
        end
      elseif string.match(url, "/data/toclist%.xml$")
        or string.match(url, "/html/cpz%.xml$") then
        local base = urlparse.absolute(url, "../html/")
        for filename in string.gmatch(html, "<filename>([^<]+)</filename>") do
          check(urlparse.absolute(base, filename))
        end
        for thumbnail in string.gmatch(html, "<thumbnail>([^<]+)</thumbnail>") do
          check(urlparse.absolute(base, "thumbnails/" .. thumbnail))
        end
      elseif string.match(url, "/index%.html$")
        and string.match(html, "xmlDoc%.load%(\"playerInfo%.xml\"%)") then
        checknewshorturl("playerInfo.xml")
        for filename in string.gmatch(html, "location%.href%s*=%s*\"([^\"]+%.html)\"") do
          check(urlparse.absolute(url, filename))
        end
      elseif string.match(url, "/playerInfo%.xml$")
        and string.match(html, "<mmsurl%s*/>") then
        for _, name in pairs({"contenturl", "contentsuburl", "contentsuburl2"}) do
          for filename in string.gmatch(html, "<" .. name .. ">([^<]+)</" .. name .. ">") do
            check(urlparse.absolute(url, "Video/" .. filename))
          end
        end
      elseif string.match(url, "/[0-9]+/xml/main%.xml$") then
        for jucha, subject in string.gmatch(html, "<subject jucha=\"([0-9]+)\"(.-)</content>%s*</subject>") do
          local base = urlparse.absolute(url, "../../" .. jucha .. "/")
          check(base .. "mobile.html")
          for _, name in pairs({"introMov", "mobileMov"}) do
            for filename in string.gmatch(subject, "<" .. name .. ">([^<]+)</" .. name .. ">") do
              check(urlparse.absolute(base, filename))
            end
          end
        end
      elseif string.match(html, "contents%.tu/js/app%-") then
        local this_week = string.match(html, "var thisWeek%s*=%s*\"([0-9]+)\"")
        if this_week and string.match(url, "/" .. this_week .. "/[a-z]+%.html$") then
          checknewshorturl("content.html")
          checknewshorturl("xml/main.xml")
          checknewshorturl("xml/summary.xml")
          checknewshorturl("download/" .. this_week .. ".pdf")
          checknewshorturl("download/" .. this_week .. ".zip")
        end
      end
      if string.match(url, "%.html?$") then
        for filename in string.gmatch(html, "[=,%(:]%s*[\"'](" .. filename_pattern .. ")[\"']") do
          if filename ~= "document.all" then
            checknewshorturl(filename)
          end
        end
      end
      for _, prefix in pairs({"createFlashObject%(", "mainflash%(", "flashWrite%(", "SwfView%(strLink%+"}) do
        for filename in string.gmatch(html, prefix .. "[\"']([^\"']+%.swf)[\"'%?]") do
          check(urlparse.absolute(url, filename))
        end
      end
    end

    if html then
      for quote, quoted in pairs({
        ["\""]=string.gsub(html, "&[qQ][uU][oO][tT];", "\""),
        ["'"]=string.gsub(html, "&#039;", "'")
      }) do
        for newurl in string.gmatch(quoted, "([^" .. quote .. "]+)") do
          if string.match(newurl, "^https?://[^/%s]+/[^\"'<>]* ") then
            newurl = string.gsub(newurl, " ", "%%20")
          end
          checknewurl(newurl)
        end
        for _, attribute in pairs({
          "[hH][rR][eE][fF]",
          "[sS][rR][cC]",
          "data%-src"
        }) do
          for newurl in string.gmatch(html, "%s" .. attribute .. "%s*=%s*" .. quote .. "([^" .. quote .. "]+)" .. quote) do
            if string.match(newurl, " ") then
              newurl = string.gsub(newurl, " ", "%%20")
              checknewurl(newurl)
            end
            checknewshorturl(newurl)
          end
        end
      end
      for newurl in string.gmatch(" " .. html, "[^a-zA-Z0-9_]url%(%s*(.-)%s*%)") do
        newurl = string.gsub(html_entities.decode(newurl), "^[\"'](.-)[\"']$", "%1")
        checknewurl(newurl)
        checknewshorturl(newurl)
      end
      for newurl in string.gmatch(html, "<link>(.-)</link>") do
        check(string.match(newurl, "^%s*<!%[CDATA%[(.-)%]%]>%s*$") or newurl)
      end
      html = string.gsub(html, "&gt;", ">")
      html = string.gsub(html, "&lt;", "<")
      html = string.gsub(html, "<span id=\"comment_len\">[0-9]+</span>/200", "")
      for newurl in string.gmatch(html, ">%s*([^<%s]+)") do
        if not string.match(newurl, "^//[^/%.]+$") then
          checknewurl(newurl)
        end
      end
    end
  end

  return urls
end

wget.callbacks.write_to_warc = function(url, http_stat)
  local headers = http_stat["response_headers"]["headers"]
  status_code = http_stat["statcode"]
  content_type = headers["content-type"] and string.lower(headers["content-type"][1]) or ""
  set_item(url["url"])

  url_count = url_count + 1
  io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
  io.stdout:flush()

  logged_response = true
  if not item_name then
    error("No item name found.")
  end

  if abortgrab then
    print("Not writing to WARC.")
    return false
  end

  if http_stat["res"] < 0 then
    return false
  end

  retry_url = true
  if status_code == 200 then
    if http_stat["len"] == 0
      or (
        http_stat["contlen"] >= 0
        and http_stat["len"] ~= http_stat["contlen"]
      ) then
      return false
    end

    local function read_record(list_field, id_field)
      local body = read_file(http_stat["local_file"])
      local data = cjson_safe.decode(body)
      if getmetatable(data) ~= cjson_safe.array_mt
        or type(data[1]) ~= "table" then
        return nil
      end
      local record = data[1]
      if list_field and getmetatable(record[list_field]) ~= cjson_safe.array_mt then
        return nil
      end
      if id_field then
        for _, row in ipairs(record[list_field]) do
          if type(row) ~= "table"
            or not string.match(tostring(row[id_field]), "^[0-9]+$") then
            return nil
          end
        end
      end
      return record, body
    end

    local home = string.match(url["url"], "^https?://www%.kocw%.net/home/(.+)$")
    local dcoll_page = nil
    if home then
      dcoll_page = string.match(home, "^dcoll/dcollCourseInfoList%.do%?page=([0-9]+)")
    end

    local streaming = string.match(url["url"], "^https?://[^/]+%.xst%.kinxcdn%.com/")
      or string.match(url["url"], "^http://vod3%.kocw%.net:1935/kocw/mp4:media/")
    local stream = nil
    if streaming then
      stream = string.match(url["url"], "%.mp4/[^/]+%.([a-z0-9]+)$")
    end

    local course_list, total_count, row_number = catalogue_fields(url["url"])
    local need_string = nil
    if home == "search/relateSearch.do" then
      need_string = "id=\"relCourseDiv\""
    elseif home and string.match(home, "^dcoll/dcollDetailCourse%.do%?kemId=") then
      need_string = "class=\"detailTitle\".-</html>"
    elseif home == "kocwStatisticsExcel.do" then
      need_string = "urn:schemas%-microsoft%-com:office:excel.-</html>"
    elseif home == "kocwStatistics.do?statType=6" then
      need_string = "/home/kocwStatisticsExcel%.do"
    elseif string.match(url["url"], "/contents/web_files/toclist%.xml$") then
      need_string = "</toc_list>"
    else
      need_string = ({
        ["imsmanifest.xml"]="</manifest>",
        ["breeze-manifest.xml"]="</breeze%-manifest>",
        ["media_root.xml"]="</media_root>",
        ["aggregation.xml"]="</aggregation>",
        ["ssproject.xml"]="</ssproject>",
        ["toclist.xml"]="</contents>",
        ["cpz.xml"]="</TOC>",
        ["output.asx"]="</ASX>"
      })[string.match(url["url"], "/([^/]+)$")]
    end

    if need_string then
      if not string.match(read_file(http_stat["local_file"]), need_string) then
        return false
      end
    elseif home == "vod.do" then
      if not vod_url(read_file(http_stat["local_file"])) then
        return false
      end
    elseif stream == "m3u8" then
      local playlist = read_file(http_stat["local_file"])
      if not string.match(playlist, "^#EXTM3U")
        or not string.match(playlist, "[\r\n][^#%s]")
        or (
          not string.match(playlist, "#EXT%-X%-STREAM%-INF:")
          and not string.match(playlist, "#EXT%-X%-ENDLIST")
        ) then
        return false
      end
    elseif stream == "mpd" then
      local manifest = read_file(http_stat["local_file"])
      if not string.match(manifest, "</MPD>")
        or not string.match(manifest, "<AdaptationSet[^>]*>.-</AdaptationSet>")
        or string.match(manifest, " r=\"%-") then
        return false
      end
      for adaptation in string.gmatch(manifest, "<AdaptationSet[^>]*>(.-)</AdaptationSet>") do
        local template = string.match(adaptation, "<SegmentTemplate%s+([^>]+)>")
        if not template
          or not string.match(template, "initialization=\"[^\"]+\"")
          or not string.match(template, "media=\"[^\"]*%$Time%$")
          or not string.match(adaptation, "<Representation%s+[^>]-id=\"[^\"]+\"")
          or not string.match(adaptation, "<S%s") then
          return false
        end
        for attributes in string.gmatch(adaptation, "<S%s+([^>]+)/>") do
          if not string.match(attributes, "d=\"[1-9][0-9]*\"") then
            return false
          end
        end
      end
    elseif course_list then
      local record = read_record(course_list, "kemId")
      if not record or type(record[total_count]) ~= "number" then
        return false
      end
      local rows = record[course_list]
      local page = tonumber(string.match(url["url"], "&page=([0-9]+)")) or 1
      local size = tonumber(string.match(url["url"], "&pageSize=([0-9]+)")) or 10
      local offset = (page - 1) * size
      if size == 0 or #rows ~= math.min(size, record[total_count] - offset) then
        return false
      end
      if rows[1] and rows[1][row_number] ~= offset + 1 then
        return false
      end
    elseif home == "special/lectures.do"
      or home == "dcoll/lectures4dcoll.do" then
      if not read_record("lectures", "id") then
        return false
      end
    elseif home == "search/searchViewCount.do" then
      local record = read_record("viewCounts")
      if not record then
        return false
      end
      local row = record["viewCounts"][1]
      if row ~= nil then
        if type(row) ~= "table" or tostring(row["kemId"]) ~= item_value then
          return false
        end
      end
    elseif home == "search/searchComment.do" then
      if not read_record("addComments") then
        return false
      end
    elseif home == "search/searchLectureLoc.do"
      or (
        item_type == "lookup"
        and url["url"] == context["entry_url"]
      ) then
      local record, body = read_record()
      if not record then
        return false
      elseif item_type == "lookup" and body == "[{}]" then
        abort_item()
      elseif record["isKmp4"] == 1 then
        local mp4_loc = record["mp4Loc"]
        if type(mp4_loc) ~= "string" or not string.match(mp4_loc, "[^%s]") then
          return false
        end
      elseif record["isKmp4"] == 0 then
        local lecture_title = record["lectureTitle"]
        local location = record["location"]
        if not (type(lecture_title) == "string" and string.match(lecture_title, "[^%s]"))
          and not (type(location) == "string" and string.match(location, "[^%s]")) then
          return false
        end
      else
        return false
      end
    elseif dcoll_page then
      local html = read_file(http_stat["local_file"])
      local count = tonumber(string.match(html, "<strong class=\"orange\">%s*([0-9]+)"))
      local offset = (tonumber(dcoll_page) - 1) * 30
      local _, rows = string.gsub(html, "dcollDetailCourse%.do%?kemId=[0-9]+", "")
      if not count
        or not string.match(html, "<td>" .. tostring(offset + 1) .. "%.</td>")
        or rows ~= math.min(30, count - offset) then
        return false
      end
    elseif home == "kocwStatistics.do?statType=5" then
      local year, month = statistics_period(read_file(http_stat["local_file"]))
      if not year or not month then
        return false
      end
    elseif (
        item_type == "course"
        or item_type == "lecture"
      )
      and (
        url["url"] == context["entry_url"]
        or string.match(home, "^cview%.do%?cid=")
      ) then
      local html = read_file(http_stat["local_file"])
      local title, _, kem_id = string.match(html, "title%s*:%s*\"(.-)\",%s*keyword%s*:%s*\"(.-)\",%s*kemId%s*:%s*\"([0-9]+)\",%s*if%s*:%s*\"([^\"]*)\"")
      local lecture_id = string.match(html, "getLidUrl%('([0-9]+)'")
      if kem_id ~= string.match(context["entry_url"], "%?kemId=([0-9]+)")
        or lecture_id ~= string.match(url["url"], "&lid=([0-9]+)")
        or not string.match(title, "[^%s]")
        or not string.match(html, "</html>") then
        return false
      end
    else
      local path = string.lower(string.match(url["url"], "^([^%?]+)"))
      local extension = string.match(path, "%.([a-z0-9]+)$")
      if streaming and extension == "ts" and http_stat["len"] % 188 ~= 0 then
        return false
      end
      local media = ({
        ["swf"]=true,
        ["pdf"]=true,
        ["mp4"]=true,
        ["zip"]=true,
        ["vtt"]=true,
        ["srt"]=true,
        ["ts"]=streaming,
        ["m4s"]=streaming
      })[extension]
      if media then
        if string.match(content_type, "^text/html") then
          return false
        end
      else
        local f = assert(io.open(http_stat["local_file"], "rb"))
        local data = assert(f:read(16384))
        f:close()
        if string.match(data, "class=[\"']notFoundPop[\"']")
          or string.match(data, "class=[\"']errorW[\"']") then
          return false
        end
      end
    end
  elseif (
      status_code == 301
      or status_code == 302
      or status_code == 307
    )
    and item_type == "url"
    and url["url"] == context["entry_url"]
    and http_stat["newloc"] then
    local newloc = fix_case(urlparse.absolute(url["url"], http_stat["newloc"]))
    if newloc == url["url"]
      or string.match(newloc, "[%s\\\"]")
      or not string.match(newloc, "^https?://[^/]+")
      or string.match(newloc, "^https?://[^/]+/error%.html")
      or string.match(newloc, "^https?://www%.riss%.kr/fobidden%.html") then
      return false
    end
  elseif status_code ~= 404 and status_code ~= 410 then
    return false
  end

  retry_url = false
  tries = 0
  return true
end

wget.callbacks.httploop_result = function(url, err, http_stat)
  status_code = http_stat["statcode"]
  set_item(url["url"])

  if not logged_response then
    url_count = url_count + 1
    io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
    io.stdout:flush()
    retry_url = true
  end
  logged_response = false

  if killgrab then
    return wget.actions.ABORT
  end

  if not item_name then
    error("No item name found.")
  end

  if item_type == "url"
    and url["url"] == context["entry_url"]
    and tries == 0 then
    local host, folder, path = string.match(url["url"], "^https?://([^/]+)/home/common/(contents[23]?)/([^%?]+%.[^/]+)$")
    if (host == "www.kocw.net" or host == "kocw.net")
      and (
        string.match(path, "^html/")
        or string.match(path, "^ucampus/")
        or (
          folder ~= "contents2"
          and string.match(path, "^document/")
        )
      ) then
      if folder == "contents2" then
        path = "contents3/" .. path
      elseif folder == "contents3" then
        path = "contents4/" .. path
      end
      allowed("http://contents.kocw.or.kr/" .. path)
    elseif (status_code == 404 or status_code == 410)
      and (
        string.match(url["url"], "/html/")
        or string.match(url["url"], "/ucampus/")
      ) then
      local newurl = string.gsub(url["url"], "_del/", "/")
      newurl = string.gsub(newurl, "^https?://kocw%-n%.xcache%.kinxcdn%.com/data/html/", "http://contents2.kocw.or.kr/KOCW/html/")
      newurl = string.gsub(newurl, "^https?://elearning%.kocw%.net/", "http://contents.kocw.or.kr/")
      newurl = string.gsub(newurl, "^https?://contents%.kocw%.net/", "http://contents.kocw.or.kr/")
      if newurl ~= url["url"] then
        allowed(newurl)
      end
    end
  end

  local newloc = nil
  if status_code >= 300 and status_code <= 399 then
    if http_stat["newloc"] then
      newloc = fix_case(urlparse.absolute(url["url"], http_stat["newloc"]))
    end
  end

  local sleep_time = 1
  if status_code == 0 or http_stat["res"] < 0 or retry_url then
    io.stdout:write("Server returned bad response. ")
    io.stdout:flush()
    tries = tries + 1
    local maxtries = 5
    if status_code == 404 or status_code == 410 or abortgrab then
      maxtries = 0
    end
    if tries > maxtries then
      io.stdout:write(" Skipping.\n")
      io.stdout:flush()
      tries = 0
      abort_item()
    else
      sleep_time = math.random(
        math.floor(math.pow(2, tries-0.5)),
        math.floor(math.pow(2, tries))
      )
      io.stdout:write("Sleeping " .. sleep_time .. " seconds.\n")
      io.stdout:flush()
      os.execute("sleep " .. sleep_time)
      return wget.actions.CONTINUE
    end
  elseif not abortgrab then
    downloaded[url["url"]] = true
  end

  os.execute("sleep " .. tostring(sleep_time))

  if abortgrab or status_code == 404 or status_code == 410 then
    local path = string.match(url["url"], "^https?://vod3%.kocw%.net/media/(v/lec/[^%?]+%.mp4)$")
    if path
      and url["url"] == context["entry_url"]
      and (
        status_code == 404
        or status_code == 410
        or status_code == 0
        or status_code == 200
        or (
          newloc
          and string.match(newloc, "^https?://vod3%.kocw%.net/error%.html$")
        )
      ) then
      allowed("http://kocw.xcache.kinxcdn.com/" .. path)
      allowed("http://kocw-n.xcache.kinxcdn.com/" .. path)
    end
    return wget.actions.EXIT
  end

  if newloc then
    if processed(newloc) or not allowed(newloc, url["url"]) then
      tries = 0
      return wget.actions.EXIT
    end
  end

  tries = 0

  return wget.actions.NOTHING
end

wget.callbacks.finish = function(start_time, end_time, wall_time, numurls, total_downloaded_bytes, total_download_time)
  local function submit_backfeed(items, key)
    local tries = 0
    local maxtries = 5
    while tries < maxtries do
      if killgrab then
        return false
      end
      local body, code, headers, status = https.request(
        "https://legacy-api.arpa.li/backfeed/legacy/" .. key,
        items .. "\0"
      )
      if code == 200 and body ~= nil and cjson.decode(body)["status_code"] == 200 then
        io.stdout:write(string.match(body, "^(.-)%s*$") .. "\n")
        io.stdout:flush()
        return nil
      end
      io.stdout:write("Failed to submit discovered URLs." .. tostring(code) .. tostring(body) .. "\n")
      io.stdout:flush()
      os.execute("sleep " .. math.floor(math.pow(2, tries)))
      tries = tries + 1
    end
    kill_grab()
    error()
  end

  local file = io.open(item_dir .. "/" .. warc_file_base .. "_bad-items.txt", "w")
  for url, _ in pairs(bad_items) do
    file:write(url .. "\n")
  end
  file:close()
  for key, data in pairs({
    ["kocw-course-nke2x23madk1lwtw"] = discovered_items["course"],
    ["kocw-lecture-gmmezvi228qzed66"] = discovered_items["lecture"],
    ["kocw-lookup-8kllsesd0acngozh"] = discovered_items["lookup"],
    ["kocw-url-xivrh599yc5agf2z"] = discovered_items["url"],
    ["kocw-url-kinxcdn-xgtv0uhgorwxohv7"] = discovered_kinxcdn,
    ["kocw-stash-lowpriority-zf9onqdxcmm9pcku"] = discovered_lowpriority,
    ["urls-w2x5ywceatps5ezp"] = discovered_outlinks
  }) do
    print("queuing for", string.match(key, "^(.+)%-"))
    local items = nil
    local count = 0
    for item, _ in pairs(data) do
      print("found item", item)
      if items == nil then
        items = item
      else
        items = items .. "\0" .. item
      end
      count = count + 1
      if count == 1000 then
        submit_backfeed(items, key)
        items = nil
        count = 0
      end
    end
    if items ~= nil then
      submit_backfeed(items, key)
    end
  end
end

wget.callbacks.before_exit = function(exit_status, exit_status_string)
  if killgrab then
    return wget.exits.IO_FAIL
  end
  if abortgrab then
    abort_item()
  end
  return exit_status
end
