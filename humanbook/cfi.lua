--[[--
Converts between KOReader XPointers and the EPUB CFIs Human Book's web and
iPhone readers store for bookmarks and highlights.

Both readers are epub.js, which names a place by counting nodes in the
spine item's XHTML exactly as written: element children (even steps) and
text-node children (odd steps), every whitespace-only text node included,
with offsets in UTF-16 code units:

    epubcfi(/6/12!/4/2[pgepubid00008]/4,/3:165,/3:201)
            └spine┘ └ body/div/p ┘ └text 2, 165..201┘

crengine builds its own DOM from the same file. Its XPointers count
same-name element siblings, as the book structure's element_xpath does, but
it drops whitespace-only text nodes between blocks and collapses runs of
whitespace inside text, so its text() steps and offsets differ from the
file's. This module parses the spine item's XHTML (CreDocument
getDocumentFileContent hands over the file) and lines its text nodes up with
crengine's, which callers read with getTextFromXPointer. No KOReader
dependencies, so it is tested with plain LuaJIT.
]]

local Cfi = {}

-- UTF-8 code points as strings.
local function characters(text)
    local out = {}
    for c in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do out[#out + 1] = c end
    return out
end

-- Code points outside the BMP are two UTF-16 units, as epub.js counts them.
local function units(c) return #c == 4 and 2 or 1 end

local SPACE = { [" "] = true, ["\t"] = true, ["\n"] = true, ["\r"] = true, ["\f"] = true }

local function isBlank(text) return not text:find("[^ \t\n\r\f]") end

-- XML parsing ---------------------------------------------------------------

local ENTITIES = { lt = "<", gt = ">", amp = "&", quot = '"', apos = "'" }

local function utf8char(code)
    if code < 0x80 then return string.char(code) end
    if code < 0x800 then
        return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
    end
    if code < 0x10000 then
        return string.char(0xE0 + math.floor(code / 0x1000), 0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
    end
    return string.char(0xF0 + math.floor(code / 0x40000), 0x80 + math.floor(code / 0x1000) % 0x40,
        0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

local function decode(text)
    return (text:gsub("&(#?[xX]?)([%w]+);", function(kind, name)
        if kind == "" then return ENTITIES[name] end
        local code = tonumber(name, kind == "#" and 10 or 16)
        return code and utf8char(code) or nil
    end))
end

local function localName(name)
    return (name:match(":(.+)$") or name):lower()
end

--- Parse XHTML into a tree as a browser's XML parser builds it: elements
-- ({type = "element", name, id, children, parent}) and text nodes
-- ({type = "text", text}), with comments and processing instructions left
-- out. CDATA sections are nodes of their own ("cdata"), which epub.js does
-- not count as text.
-- @treturn table|nil the document node, whose one element child is <html>
function Cfi.parseXhtml(xml)
    if type(xml) ~= "string" then return nil end
    local root = { type = "document", children = {} }
    local current = root
    local pos, len = 1, #xml
    local function append(node)
        node.parent = current
        current.children[#current.children + 1] = node
    end
    while pos <= len do
        local lt = xml:find("<", pos, true)
        if not lt then
            if current ~= root then append({ type = "text", text = decode(xml:sub(pos)) }) end
            break
        end
        if lt > pos and current ~= root then
            append({ type = "text", text = decode(xml:sub(pos, lt - 1)) })
        end
        if xml:sub(lt, lt + 3) == "<!--" then
            local close = xml:find("-->", lt + 4, true)
            pos = close and close + 3 or len + 1
        elseif xml:sub(lt, lt + 8) == "<![CDATA[" then
            local close = xml:find("]]>", lt + 9, true)
            if current ~= root then
                append({ type = "cdata", text = xml:sub(lt + 9, (close or len + 1) - 1) })
            end
            pos = close and close + 3 or len + 1
        elseif xml:sub(lt, lt + 1) == "<?" then
            local close = xml:find("?>", lt + 2, true)
            pos = close and close + 2 or len + 1
        elseif xml:sub(lt, lt + 1) == "<!" then
            -- A doctype, perhaps with an internal subset in brackets.
            local depth, i = 0, lt + 2
            while i <= len do
                local c = xml:sub(i, i)
                if c == "[" then depth = depth + 1
                elseif c == "]" then depth = depth - 1
                elseif c == ">" and depth <= 0 then break end
                i = i + 1
            end
            pos = i + 1
        elseif xml:sub(lt, lt + 1) == "</" then
            local name, close = xml:match("^</%s*([^%s>]+)%s*()>", lt)
            pos = close and close + 1 or len + 1
            name = name and localName(name)
            -- Close up to the matching element, so a stray end tag cannot
            -- climb past the document.
            local node = current
            while node ~= root and node.name ~= name do node = node.parent end
            if node ~= root then current = node.parent end
        else
            -- The tag ends at the first > outside a quoted attribute value.
            local i, quote = lt + 1, nil
            while i <= len do
                local c = xml:sub(i, i)
                if quote then
                    if c == quote then quote = nil end
                elseif c == '"' or c == "'" then
                    quote = c
                elseif c == ">" then
                    break
                end
                i = i + 1
            end
            local tag = xml:sub(lt + 1, i - 1)
            pos = i + 1
            local self_closing = tag:sub(-1) == "/"
            if self_closing then tag = tag:sub(1, -2) end
            local name = tag:match("^([^%s/]+)")
            if name then
                local node = { type = "element", name = localName(name), children = {} }
                for key, _, value in tag:gmatch("([^%s=]+)%s*=%s*([\"'])(.-)%2") do
                    if localName(key) == "id" then node.id = decode(value) end
                end
                append(node)
                if not self_closing then current = node end
            end
        end
    end
    return root
end

local function elementChildren(node)
    if not node.elements then
        local list = {}
        for _, child in ipairs(node.children) do
            if child.type == "element" then list[#list + 1] = child end
        end
        node.elements = list
    end
    return node.elements
end

local function textChildren(node)
    if not node.texts then
        local list = {}
        for _, child in ipairs(node.children) do
            if child.type == "text" then list[#list + 1] = child end
        end
        node.texts = list
    end
    return node.texts
end

local function indexOf(list, item)
    for i, v in ipairs(list) do if v == item then return i end end
end

local function htmlElement(document)
    for _, child in ipairs(elementChildren(document)) do
        if child.name == "html" then return child end
    end
end

-- Whitespace ---------------------------------------------------------------

--- Line a text node's text in the file up with crengine's copy of it, which
-- collapses whitespace runs to one space and may drop them at the edges.
-- @treturn table|nil {to_cr = {[i] = j}, from_cr = {[j] = i}}: boundaries,
-- before code point i of the file and j of crengine's text, 0-based
function Cfi.alignText(source, crengine)
    local s, c = characters(source), characters(crengine)
    local to_cr, from_cr = {}, {}
    local i, j = 1, 1
    while i <= #s do
        local a, b = s[i], c[j]
        if b and (a == b or SPACE[a] and SPACE[b]) then
            to_cr[i - 1] = j - 1
            from_cr[j - 1] = from_cr[j - 1] or i - 1
            i, j = i + 1, j + 1
        elseif SPACE[a] then
            to_cr[i - 1] = j - 1
            i = i + 1
        else
            return nil
        end
    end
    while c[j] do
        if not SPACE[c[j]] then return nil end
        from_cr[j - 1] = from_cr[j - 1] or #s
        j = j + 1
    end
    to_cr[#s] = #c
    from_cr[#c] = from_cr[#c] or #s
    return { to_cr = to_cr, from_cr = from_cr, source = s, crengine = c }
end

--- Pair an element's text nodes in the file with crengine's (`crengine` is
-- their texts in order), skipping the whitespace-only ones crengine dropped.
-- @treturn table {[file index] = crengine index}, {[crengine index] = file index}
function Cfi.matchTexts(sources, crengine)
    local to_cr, from_cr = {}, {}
    local j = 1
    for i, source in ipairs(sources) do
        local cr = crengine[j]
        if cr == nil then break end
        if Cfi.alignText(source, cr) then
            to_cr[i], from_cr[j] = j, i
            j = j + 1
        elseif not isBlank(source) and isBlank(cr) then
            -- A space crengine kept where the file has none of its own would
            -- shift every node after it; skip it and try again.
            j = j + 1
            cr = crengine[j]
            if cr and Cfi.alignText(source, cr) then
                to_cr[i], from_cr[j] = j, i
                j = j + 1
            end
        end
    end
    return to_cr, from_cr
end

-- Places -------------------------------------------------------------------

-- A place in a spine item's file: the elements from <body> down to the
-- text node, the node, and a UTF-16 offset into its text.

local function utf16Offset(text, codepoints)
    local n, offset = 0, 0
    for _, c in ipairs(characters(text)) do
        if n >= codepoints then break end
        offset, n = offset + units(c), n + 1
    end
    return offset
end

local function codepointOffset(text, utf16)
    local n, offset = 0, 0
    for _, c in ipairs(characters(text)) do
        if offset >= utf16 then break end
        offset, n = offset + units(c), n + 1
    end
    return n
end

local function sameNameIndex(node)
    local n = 0
    for _, sibling in ipairs(elementChildren(node.parent)) do
        if sibling.name == node.name then n = n + 1 end
        if sibling == node then return n end
    end
end

--- The element path crengine names, with every index written out, which
-- KOReader accepts at any DOM version: "body[1]/div[1]/p[2]".
local function xpath(element)
    local steps = {}
    local node = element
    while node and node.type == "element" and node.name ~= "html" do
        table.insert(steps, 1, string.format("%s[%d]", node.name, sameNameIndex(node)))
        node = node.parent
    end
    return table.concat(steps, "/")
end

local function firstText(element)
    for _, child in ipairs(element.children) do
        if child.type == "text" and not isBlank(child.text) then return child end
        if child.type == "element" then
            local found = firstText(child)
            if found then return found end
        end
    end
end

--- A crengine XPointer as a place in the file.
-- `ctx`: document (Cfi.parseXhtml of the spine item), fragment (its
-- DocFragment number) and texts(element_xpointer), crengine's texts of an
-- element's text nodes, in order.
-- @treturn table|nil {node, offset}, or nil and why
function Cfi.placeOfXPointer(xpointer, ctx)
    if type(xpointer) ~= "string" then return nil, "no xpointer" end
    local rest = xpointer:match("^/body[^/]*/DocFragment[^/]*/(.*)$")
    if not rest then return nil, "no DocFragment" end
    local path, offset = rest:match("^(.-)%.(%d+)$")
    path, offset = path or rest, tonumber(offset) or 0
    local node = htmlElement(ctx.document)
    if not node then return nil, "no <html>" end
    local text_step
    for step in path:gmatch("[^/]+") do
        local name, n = step:match("^([^%[]+)%[(%d+)%]$")
        name, n = name or step, tonumber(n) or 1
        if name == "text()" then
            text_step = n
            break
        end
        local found, count = nil, 0
        for _, child in ipairs(elementChildren(node)) do
            if child.name == name:lower() then
                count = count + 1
                if count == n then found = child break end
            end
        end
        if not found then return nil, "no " .. step .. " in the file" end
        node = found
    end
    if not text_step then
        -- An element's own position, as a page start can be: its first words.
        local text = firstText(node)
        if not text then return nil, "no text in element" end
        return { node = text, offset = 0 }
    end
    local element_xp = string.format("/body/DocFragment[%d]/%s", ctx.fragment, xpath(node))
    local crengine = ctx.texts(element_xp)
    local sources = {}
    for i, text in ipairs(textChildren(node)) do sources[i] = text.text end
    local _, from_cr = Cfi.matchTexts(sources, crengine)
    local index = from_cr[text_step]
    if not index then return nil, "text node not in the file" end
    local text = textChildren(node)[index]
    local aligned = Cfi.alignText(text.text, crengine[text_step])
    local cp = aligned and aligned.from_cr[math.min(offset, #aligned.crengine)]
    if not cp then return nil, "offset not in the file" end
    return { node = text, offset = utf16Offset(text.text, cp) }
end

--- A place in the file as a crengine XPointer (`ctx` as placeOfXPointer).
-- A whitespace-only text node crengine dropped lands at the start of the
-- next text it kept.
function Cfi.xpointerOfPlace(place, ctx)
    local text = place.node
    local element = text.parent
    local element_xp = string.format("/body/DocFragment[%d]/%s", ctx.fragment, xpath(element))
    local crengine = ctx.texts(element_xp)
    local sources, mine = {}, nil
    for i, t in ipairs(textChildren(element)) do
        sources[i] = t.text
        if t == text then mine = i end
    end
    local to_cr = Cfi.matchTexts(sources, crengine)
    local k = to_cr[mine]
    if not k then
        for i = mine + 1, #sources do
            if to_cr[i] then return string.format("%s/text()[%d].0", element_xp, to_cr[i]) end
        end
        return element_xp .. ".0"
    end
    local aligned = Cfi.alignText(text.text, crengine[k])
    local cp = codepointOffset(text.text, place.offset)
    local cr = aligned and aligned.to_cr[math.min(cp, #aligned.source)]
    if not cr then return nil, "offset not in crengine's text" end
    return string.format("%s/text()[%d].%d", element_xp, k, cr)
end

-- CFI strings --------------------------------------------------------------

-- epub.js's steps from <body> down to the text node: elements counted among
-- element siblings with their ids, the text node among text siblings.
local function steps(place)
    local list = {}
    local node = place.node
    table.insert(list, { type = "text", index = indexOf(textChildren(node.parent), node) - 1 })
    node = node.parent
    while node.parent and node.parent.type ~= "document" do
        table.insert(list, 1, {
            type = "element", index = indexOf(elementChildren(node.parent), node) - 1, id = node.id,
        })
        node = node.parent
    end
    return list
end

local function stepString(step)
    local n = step.type == "element" and (step.index + 1) * 2 or step.index * 2 + 1
    return step.id and string.format("%d[%s]", n, step.id) or tostring(n)
end

local function joinSteps(list, from, to)
    local parts = {}
    for i = from, to do parts[#parts + 1] = stepString(list[i]) end
    return #parts > 0 and "/" .. table.concat(parts, "/") or ""
end

local function base(spine_index)
    -- The package document's spine is its third child (/6) and itemrefs are
    -- even steps; the web writes no idref assertion.
    return string.format("epubcfi(/6/%d!", (spine_index + 1) * 2)
end

--- A bookmark's CFI: the place in spine item `spine_index`.
function Cfi.point(spine_index, place)
    local list = steps(place)
    return base(spine_index) .. joinSteps(list, 1, #list) .. ":" .. place.offset .. ")"
end

--- A highlight's CFI, laid out as epub.js lays out a range: the steps both
-- ends share, then each end's own, the last step always in the ends.
function Cfi.range(spine_index, from, to)
    local a, b = steps(from), steps(to)
    local shared = 0
    while shared < #a - 1 and shared < #b - 1 do
        local x, y = a[shared + 1], b[shared + 1]
        if x.type ~= y.type or x.index ~= y.index or x.id ~= y.id then break end
        shared = shared + 1
    end
    return base(spine_index) .. joinSteps(a, 1, shared)
        .. "," .. joinSteps(a, shared + 1, #a) .. ":" .. from.offset
        .. "," .. joinSteps(b, shared + 1, #b) .. ":" .. to.offset .. ")"
end

local function parseSteps(component)
    local list, offset = {}, nil
    local path, terminal = component:match("^([^:]*):?(.*)$")
    offset = tonumber(terminal:match("^(%d+)"))
    for part in path:gmatch("[^/]+") do
        local n, id = part:match("^(%d+)%[?([^%]]*)%]?$")
        n = tonumber(n)
        if not n then return nil end
        list[#list + 1] = n % 2 == 0 and { type = "element", index = n / 2 - 1, id = id ~= "" and id or nil }
            or { type = "text", index = (n - 1) / 2 }
    end
    return list, offset
end

--- Read an epub.js CFI.
-- @treturn table|nil {spine_index, start = {steps, offset}, finish = {steps, offset} or nil}
function Cfi.parse(cfi)
    if type(cfi) ~= "string" then return nil end
    local inner = cfi:match("^epubcfi%((.*)%)$")
    if not inner then return nil end
    local package_part, content = inner:match("^([^!]*)!(.*)$")
    if not package_part then return nil end
    local package_steps = parseSteps(package_part)
    if not package_steps or not package_steps[2] then return nil end
    local spine_index = package_steps[2].index
    local parts = {}
    for part in (content .. ","):gmatch("([^,]*),") do parts[#parts + 1] = part end
    local result = { spine_index = spine_index }
    if #parts == 3 then
        local shared = parseSteps(parts[1]) or {}
        local s, so = parseSteps(parts[2])
        local e, eo = parseSteps(parts[3])
        if not (s and e) then return nil end
        local function joined(own)
            local list = {}
            for _, step in ipairs(shared) do list[#list + 1] = step end
            for _, step in ipairs(own) do list[#list + 1] = step end
            return list
        end
        result.start = { steps = joined(s), offset = so }
        result.finish = { steps = joined(e), offset = eo }
    elseif #parts == 1 then
        local s, so = parseSteps(parts[1])
        if not s then return nil end
        result.start = { steps = s, offset = so }
    else
        return nil
    end
    return result
end

local function findById(node, id)
    for _, child in ipairs(elementChildren(node)) do
        if child.id == id then return child end
        local found = findById(child, id)
        if found then return found end
    end
end

--- The place in the file one end of a parsed CFI names, as epub.js finds
-- it: by position, or by id where the position does not hold that id.
function Cfi.placeOfSteps(document, point)
    local node = htmlElement(document)
    if not node then return nil, "no <html>" end
    for _, step in ipairs(point.steps) do
        if step.type == "element" then
            local child = elementChildren(node)[step.index + 1]
            if step.id and (not child or child.id ~= step.id) then child = findById(document, step.id) end
            node = child
        else
            node = node.type == "element" and textChildren(node)[step.index + 1] or nil
        end
        if not node then return nil, "step not in the file" end
    end
    if node.type == "element" then
        node = firstText(node)
        if not node then return nil, "no text at the place" end
        return { node = node, offset = 0 }
    end
    local length = 0
    for _, c in ipairs(characters(node.text)) do length = length + units(c) end
    return { node = node, offset = math.min(point.offset or 0, length) }
end

return Cfi
