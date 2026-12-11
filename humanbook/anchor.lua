-- Portable source EPUB text-node position. Wire offsets are UTF-16; crengine
-- uses Unicode scalar offsets. Element/text sibling paths preserve inline
-- markup and note links without flattening them into a different paragraph.
local Anchor = {}
local function characters(text)
    local out = {}
    for c in text:gmatch('[%z\1-\127\194-\244][\128-\191]*') do out[#out + 1] = c end
    return out
end
local function units(c) return #c == 4 and 2 or 1 end
local function length(chars)
    local n = 0; for _, c in ipairs(chars) do n = n + units(c) end; return n
end
local function context(chars, offset)
    local parts, at = {}, 0
    for _, c in ipairs(chars) do
        if at >= math.max(0, offset - 16) and at < offset + 32 then parts[#parts + 1] = c end
        at = at + units(c)
    end
    return table.concat(parts)
end
function Anchor.fromXPointer(xp, spine, revision, text)
    if not revision or type(text) ~= 'string' then return nil end
    local path, cp = xp:match('^/body[^/]*/DocFragment[^/]*/(.*)%.(%d+)$')
    if not path or not path:match('/text%(%)') then return nil end
    local steps = {}
    for part in path:gmatch('[^/]+') do
        if not part:match('%[%d+%]$') then part = part .. '[1]' end
        steps[#steps+1] = part
    end
    local chars, offset = characters(text), 0
    cp = tonumber(cp)
    if cp > #chars then return nil end
    for i=1,cp do offset = offset + units(chars[i]) end
    return {format='hb-text-1', revision=revision, spine=spine, path=table.concat(steps,'/'),
        offset=offset, length=length(chars), context=context(chars,offset)}
end
function Anchor.parse(locator, revision, decode)
    if type(locator) ~= 'string' or locator:sub(1,1) ~= '{' or not revision then return nil end
    local ok, a = pcall(decode, locator)
    if not ok or type(a) ~= 'table' or a.format ~= 'hb-text-1' or a.revision ~= revision
        or type(a.spine) ~= 'number' or type(a.path) ~= 'string' or type(a.offset) ~= 'number'
        or a.offset < 0 or a.offset % 1 ~= 0 or type(a.length) ~= 'number' or a.offset > a.length
        or type(a.context) ~= 'string' then return nil end
    for part in a.path:gmatch('[^/]+') do
        if not (part:match('^[%a][%w_-]*%[%d+%]$') or part:match('^text%(%)%[%d+%]$')) then return nil end
    end
    if not a.path:match('^body%[1%]/') or not a.path:match('/text%(%)%[%d+%]$') then return nil end
    return a
end
function Anchor.toXPointer(a, fragments, document)
    local fragment = fragments.fragment[a.spine]
    if not fragment then return nil end
    local base = '/body/DocFragment[' .. fragment .. ']/' .. a.path
    -- Explicit [1] is accepted by both supported DOM versions.
    local text = document:getTextFromXPointer(base .. '.0')
    if type(text) ~= 'string' then return nil end
    local chars = characters(text)
    if length(chars) ~= a.length or context(chars,a.offset) ~= a.context then return nil end
    local offset, cp = 0, 0
    for _, c in ipairs(chars) do
        if offset == a.offset then break end
        offset = offset + units(c); cp = cp + 1
    end
    if offset ~= a.offset then return nil end
    local xp = base .. '.' .. cp
    return document:isXPointerInDocument(xp) and xp or nil
end
return Anchor
