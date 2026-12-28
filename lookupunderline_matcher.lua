--[[--
Finds looked up words in a piece of text.

Positions are counted in characters (not bytes), as crengine xpointers offsets are.
--]]--

local Utf8Proc = require("ffi/utf8proc")
local util = require("util")

local Matcher = {}

local UTF8_CHAR = "[%z\1-\127\192-\255][\128-\191]*"
local SOFT_HYPHEN = "\u{00AD}"

-- Multi-byte characters that are not part of a word
local function isSeparator(c)
    local b1, b2 = c:byte(1, 2)
    if b1 == 0xC2 then return b2 ~= 0xAA and b2 ~= 0xB5 and b2 ~= 0xBA end -- U+0080-00BF, except ª µ º
    if b1 == 0xE2 then return b2 <= 0xAF end -- U+2000-2BFF: punctuation, symbols
    if b1 == 0xE3 then return b2 == 0x80 end -- U+3000-303F: CJK punctuation
    if b1 == 0xEF then return b2 == 0xBC or b2 == 0xBD or b2 == 0xBB end -- fullwidth forms, BOM
    return b1 == 0xF0 and b2 == 0x9F -- emojis
end

-- Cache of char => { normalized char, is part of a word }
local char_info = {}
local function getCharInfo(c)
    local info = char_info[c]
    if not info then
        local norm, is_word
        if #c == 1 then
            norm = c:find("%s") and " " or c:lower()
            is_word = c:find("%w") ~= nil
        elseif c == SOFT_HYPHEN then
            norm, is_word = "", true
        elseif c == "\u{2019}" or c == "\u{02BC}" then
            norm, is_word = "'", false
        elseif c == "\u{00A0}" then
            norm, is_word = " ", false
        elseif isSeparator(c) then
            norm, is_word = c, false
        else
            norm = Utf8Proc.lowercase(c, false)
            -- CJK is written without spaces: any position is a word boundary
            is_word = not util.isCJKChar(c)
        end
        info = { norm, is_word }
        char_info[c] = info
    end
    return info
end

--- Normalizes a word, so that it can be compared with others.
function Matcher.normalize(word)
    local t = {}
    for c in word:gmatch(UTF8_CHAR) do
        t[#t + 1] = getCharInfo(c)[1]
    end
    return (table.concat(t):gsub(" +", " "):gsub("^ ", ""):gsub(" $", ""))
end

--- Prepares a set of normalized words for find().
function Matcher.compile(words)
    local compiled = { singles = {}, others = {}, empty = true }
    for word in pairs(words) do
        local is_single = word ~= ""
        for c in word:gmatch(UTF8_CHAR) do
            if not getCharInfo(c)[2] then
                is_single = false
                break
            end
        end
        if is_single then
            compiled.singles[word] = true -- plain words: hash lookup
            compiled.empty = false
        elseif word ~= "" then
            table.insert(compiled.others, word) -- phrases, hyphenated words, CJK: substring search
            compiled.empty = false
        end
    end
    return compiled
end

--- Returns an array of { first, last, word }, first and last being 0-based
--- char offsets, with last excluded.
function Matcher.find(text, compiled)
    local matches = {}
    if compiled.empty then return matches end
    local norm = {}     -- normalized chars
    local start_at = {} -- byte position in the normalized text => char offset
    local end_at = {}   -- last byte position in the normalized text => char offset
    local is_word = {}  -- char offset => is part of a word
    local pos, offset = 1, 0
    local token, token_start = {}, nil
    local function flush()
        if token_start then
            local word = table.concat(token)
            if compiled.singles[word] then
                table.insert(matches, { token_start, offset, word })
            end
            token, token_start = {}, nil
        end
    end
    for c in text:gmatch(UTF8_CHAR) do
        local info = getCharInfo(c)
        local n = info[1]
        if n == " " and norm[#norm] == " " then
            n = "" -- collapse consecutive spaces
        end
        is_word[offset] = info[2]
        if info[2] then
            token_start = token_start or offset
            token[#token + 1] = n
        else
            flush()
        end
        if n ~= "" then
            norm[#norm + 1] = n
            start_at[pos] = offset
            pos = pos + #n
            end_at[pos - 1] = offset
        end
        offset = offset + 1
    end
    flush()

    if #compiled.others > 0 then
        local norm_text = table.concat(norm)
        for _, word in ipairs(compiled.others) do
            local init = 1
            while true do
                local s, e = norm_text:find(word, init, true)
                if not s then break end
                local first, last = start_at[s], end_at[e]
                if first and last
                        and not (is_word[first] and is_word[first - 1])
                        and not (is_word[last] and is_word[last + 1]) then
                    table.insert(matches, { first, last + 1, word })
                    init = e + 1
                else
                    init = s + 1
                end
            end
        end
    end
    return matches
end

return Matcher
