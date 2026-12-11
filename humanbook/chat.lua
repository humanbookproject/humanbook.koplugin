--[[--
Chat: the messages `POST /chat` takes and the reply it streams.

The API takes the whole conversation each time (Vercel AI SDK UIMessages),
with a selected passage as a `data-selection` part ahead of the question, as
the web and iPhone send it. The reply is a UI message stream: server-sent
events whose `text-delta` parts make up the answer. A reply can end by
offering choices (`{id, label}`), in a tool's output or a `data-choices` part;
the reader taps one to send its label with a `data-choice` part naming its id.
The server decides what each id means.
]]

local Chat = {}

-- What web and iPhone send when the reader asks about a passage without typing.
Chat.EXPLAIN = "Explain this."
-- The API rejects longer passages.
local MAX_PASSAGE = 2000

local counter = 0
local function nextId(prefix)
    counter = counter + 1
    return string.format("%s-%d-%d", prefix, os.time(), counter)
end

--- A user message: the question, with the passage ahead of it on the first,
-- and the id of the choice when the reader tapped one.
function Chat.userMessage(question, passage, choice)
    local parts = {}
    if passage then
        parts[#parts + 1] = {
            type = "data-selection",
            data = {
                text = passage.text:sub(1, MAX_PASSAGE),
                chunkIndex = passage.chunk_index,
                sectionTitle = passage.section_title,
            },
        }
    end
    if choice then
        parts[#parts + 1] = { type = "data-choice", data = { id = choice } }
    end
    parts[#parts + 1] = { type = "text", text = question }
    return { id = nextId("kobo-user"), role = "user", parts = parts }
end

function Chat.assistantMessage(text)
    return { id = nextId("kobo-assistant"), role = "assistant", parts = { { type = "text", text = text } } }
end

function Chat.body(messages, book_id, chunk_index)
    return { messages = messages, context = { userBookId = book_id, currentChunkIndex = chunk_index } }
end

--- The `{id, label}` choices in `list`, or nil when there are none.
local function choicesFrom(list)
    if type(list) ~= "table" then return nil end
    local choices = {}
    for _, choice in ipairs(list) do
        if type(choice) == "table" and type(choice.id) == "string" and type(choice.label) == "string" then
            choices[#choices + 1] = { id = choice.id, label = choice.label }
        end
    end
    return #choices > 0 and choices or nil
end

--- The answer from a whole UI message stream and the choices it offers, or
-- nil and the error it reported. A reply offers one set of choices, so the
-- last one seen wins.
function Chat.parseStream(raw)
    local deltas, err, choices = {}, nil, nil
    for line in (raw or ""):gmatch("[^\r\n]+") do
        local payload = line:match("^data:%s*(.-)%s*$")
        if payload and payload ~= "[DONE]" then
            local ok, event = pcall(require("json").decode, payload)
            if ok and type(event) == "table" then
                if event.type == "text-delta" and type(event.delta) == "string" then
                    deltas[#deltas + 1] = event.delta
                elseif event.type == "tool-output-available" and type(event.output) == "table" then
                    choices = choicesFrom(event.output.choices) or choices
                elseif event.type == "data-choices" and type(event.data) == "table" then
                    choices = choicesFrom(event.data.choices) or choices
                elseif event.type == "error" then
                    err = type(event.errorText) == "string" and event.errorText or "the assistant hit an error"
                end
            end
        end
    end
    local text = table.concat(deltas):gsub("^%s+", ""):gsub("%s+$", "")
    if text == "" then return nil, err or "no answer" end
    return text, nil, choices
end

--- Answers come as Markdown; an e-ink text viewer shows it as plain text.
function Chat.plainText(markdown)
    local lines = {}
    for line in (markdown .. "\n"):gmatch("(.-)\n") do
        line = line:gsub("^%s*#+%s+", "")
            :gsub("^(%s*)[%*%-]%s+", "%1• ")
            :gsub("%*%*(.-)%*%*", "%1")
            :gsub("__(.-)__", "%1")
            :gsub("%*([^%*]+)%*", "%1")
            :gsub("`([^`]+)`", "%1")
            :gsub("%[([^%]]+)%]%([^%)]+%)", "%1")
        lines[#lines + 1] = line
    end
    return table.concat(lines, "\n")
end

--- The conversation as the answer viewer shows it: the passage, then each
-- question and answer. `turns` are {question = label, answer = text}.
function Chat.transcript(passage, turns)
    local out = {}
    if passage then
        out[#out + 1] = "“" .. passage.text .. "”"
        if passage.location then out[#out + 1] = passage.location end
        out[#out + 1] = ""
    end
    for i, turn in ipairs(turns) do
        if i > 1 then out[#out + 1] = "" end
        out[#out + 1] = "You: " .. turn.question
        out[#out + 1] = ""
        out[#out + 1] = Chat.plainText(turn.answer)
    end
    return table.concat(out, "\n")
end

return Chat
