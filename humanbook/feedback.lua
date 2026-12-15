--[[--
Rating a chat answer: the body `POST /chat/feedback` takes.

Web and iPhone send the same thing: the rated reply's id, the rating (1 or -1,
or 0 to take it back), an optional note and the conversation up to the reply,
so a poor answer can be read back with what led to it. The Kobo can add a
screenshot of the chat. The Kobo offers no
reasons to pick from, since choosing one before typing is a step too many on
e-ink; whatever the reader writes goes in `comment`.
]]

local Feedback = {}

-- The API rejects longer notes. It counts characters, so cutting by bytes
-- always fits.
Feedback.MAX_COMMENT = 500

--- A version 4 UUID from 32 random hex digits.
function Feedback.uuid(hex)
    local variant = string.format("%x", 8 + tonumber(hex:sub(17, 17), 16) % 4)
    return table.concat({
        hex:sub(1, 8), hex:sub(9, 12), "4" .. hex:sub(14, 16), variant .. hex:sub(18, 20), hex:sub(21, 32),
    }, "-")
end

local function trimmed(text)
    if type(text) ~= "string" then return nil end
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    if text == "" then return nil end
    if #text > Feedback.MAX_COMMENT then
        -- Drop the last character whole, so a cut never splits a UTF-8 sequence.
        text = text:sub(1, Feedback.MAX_COMMENT):gsub("[\192-\255][\128-\191]*$", "")
    end
    return text
end

--- One UI message as the API stores it: its text, and the passage it was
-- about when it carried one.
local function entry(message)
    local texts, selection = {}, nil
    for _, part in ipairs(message.parts or {}) do
        if part.type == "text" then
            texts[#texts + 1] = part.text
        elseif part.type == "data-selection" and type(part.data) == "table" then
            selection = { text = part.data.text, chunkIndex = part.data.chunkIndex }
        end
    end
    return { id = message.id, role = message.role, text = table.concat(texts, "\n"), selection = selection }
end

--- `messages` are the conversation's UI messages; the rated one, `message_id`,
-- ends the conversation sent, so later follow-ups are left out.
function Feedback.body(args)
    local conversation = {}
    for _, message in ipairs(args.messages) do
        conversation[#conversation + 1] = entry(message)
        if message.id == args.message_id then break end
    end
    return {
        id = args.id,
        messageId = args.message_id,
        bookId = args.book_id,
        rating = args.rating,
        comment = args.rating ~= 0 and trimmed(args.comment) or nil,
        client = "kobo",
        mode = "text",
        chunkIndex = args.chunk_index,
        conversation = conversation,
        screenshot = args.screenshot,
    }
end

return Feedback
