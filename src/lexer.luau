--!strict
--!optimize 2
--[[
	vlua.lexer
	byte oriented lua 5.1 tokenizer. the source lives in a buffer and is read with
	buffer.readu8, so no per character strings are ever allocated.

	single character tokens use their byte value, everything else starts at 256.
]]

local buffer_readu8 = buffer.readu8
local buffer_readstring = buffer.readstring
local buffer_writeu8 = buffer.writeu8
local buffer_copy = buffer.copy
local buffer_len = buffer.len
local buffer_create = buffer.create
local bit32_btest = bit32.btest
local string_format = string.format
local string_char = string.char

-- token ids

const tk = table.freeze({
	["and"] = 257,
	["break"] = 258,
	["do"] = 259,
	["else"] = 260,
	["elseif"] = 261,
	["end"] = 262,
	["false"] = 263,
	["for"] = 264,
	["function"] = 265,
	["if"] = 266,
	["in"] = 267,
	["local"] = 268,
	["nil"] = 269,
	["not"] = 270,
	["or"] = 271,
	["repeat"] = 272,
	["return"] = 273,
	["then"] = 274,
	["true"] = 275,
	["until"] = 276,
	["while"] = 277,
	concat = 278,
	dots = 279,
	eq = 280,
	ge = 281,
	le = 282,
	ne = 283,
	name = 284,
	number = 285,
	string = 286,
	eos = 287,
	interpolated = 288, -- `text {expr} text` (luau string interpolation)
})

const token_names: { [number]: string } = table.freeze({
	[tk["and"]] = "and",
	[tk["break"]] = "break",
	[tk["do"]] = "do",
	[tk["else"]] = "else",
	[tk["elseif"]] = "elseif",
	[tk["end"]] = "end",
	[tk["false"]] = "false",
	[tk["for"]] = "for",
	[tk["function"]] = "function",
	[tk["if"]] = "if",
	[tk["in"]] = "in",
	[tk["local"]] = "local",
	[tk["nil"]] = "nil",
	[tk["not"]] = "not",
	[tk["or"]] = "or",
	[tk["repeat"]] = "repeat",
	[tk["return"]] = "return",
	[tk["then"]] = "then",
	[tk["true"]] = "true",
	[tk["until"]] = "until",
	[tk["while"]] = "while",
	[tk.concat] = "..",
	[tk.dots] = "...",
	[tk.eq] = "==",
	[tk.ge] = ">=",
	[tk.le] = "<=",
	[tk.ne] = "~=",
	[tk.name] = "<name>",
	[tk.number] = "<number>",
	[tk.string] = "<string>",
	[tk.eos] = "<eof>",
	[tk.interpolated] = "<interpolated string>",
})

local keywords: { [string]: number } = {}
for id, text in token_names do
	if id <= tk["while"] then
		keywords[text] = id
	end
end
table.freeze(keywords)

-- character classes, packed into a 256 byte lookup buffer

const class_alpha = 1 -- a-z A-Z _
const class_digit = 2 -- 0-9
const class_space = 4 -- whitespace
const class_newline = 8 -- \n \r
const class_alnum = 3

local classes = buffer_create(256)
for c = 0, 255 do
	local flags = 0
	if (c >= 97 and c <= 122) or (c >= 65 and c <= 90) or c == 95 then
		flags += class_alpha
	end
	if c >= 48 and c <= 57 then
		flags += class_digit
	end
	if c == 32 or (c >= 9 and c <= 13) then
		flags += class_space
	end
	if c == 10 or c == 13 then
		flags += class_newline
	end
	buffer_writeu8(classes, c, flags)
end

local function has_class(c: number, class: number): boolean
	return c >= 0 and bit32_btest(buffer_readu8(classes, c), class)
end

-- byte constants

const eoz = -1
const byte_newline = 10
const byte_return = 13
const byte_minus = 45
const byte_open_bracket = 91
const byte_close_bracket = 93
const byte_equals = 61
const byte_less = 60
const byte_greater = 62
const byte_tilde = 126
const byte_double_quote = 34
const byte_single_quote = 39
const byte_dot = 46
const byte_backslash = 92
const byte_e_lower = 101
const byte_e_upper = 69
const byte_plus = 43
const byte_backtick = 96
const byte_brace_open = 123
const byte_brace_close = 125

const max_lines = 2147483645

export type lex_state = {
	src: buffer,
	src_len: number,
	pos: number, -- offset of current
	current: number, -- current byte, eoz at end
	line: number,
	last_line: number,

	token: number,
	seminfo: any,
	token_start: number,
	ahead_token: number,
	ahead_seminfo: any,

	scratch: buffer,
	scratch_len: number,

	chunk_id: string,
	level: number,
	fs: any, -- owned by the parser
}

-- chunk names

local function chunk_id(source: string): string
	const max_len = 80
	local first = string.byte(source, 1)
	if first == 61 then -- "=name"
		return string.sub(source, 2, max_len)
	elseif first == 64 then -- "@file"
		local name = string.sub(source, 2)
		local budget = max_len - 8
		if #name > budget then
			return "..." .. string.sub(name, -budget)
		end
		return name
	end
	local line_end = string.find(source, "[\n\r]")
	local text = if line_end then string.sub(source, 1, line_end - 1) else source
	local budget = max_len - 15
	local truncated = line_end ~= nil or #text > budget
	if #text > budget then
		text = string.sub(text, 1, budget)
	end
	return string_format('[string "%s%s"]', text, if truncated then "..." else "")
end

-- errors

local function token_to_string(token: number): string
	local name = token_names[token]
	if name then
		return name
	elseif token < 32 then
		return string_format("char(%d)", token)
	end
	return string_char(token)
end

local function raw_token_text(ls: lex_state): string
	local stop = math.min(ls.pos, ls.src_len)
	return buffer_readstring(ls.src, ls.token_start, math.max(stop - ls.token_start, 0))
end

local function lex_error(ls: lex_state, message: string, token: number?): never
	local text = string_format("%s:%d: %s", ls.chunk_id, ls.line, message)
	if token then
		local near = if token == tk.name or token == tk.string or token == tk.number
			then raw_token_text(ls)
			else token_to_string(token)
		text = string_format("%s near '%s'", text, near)
	end
	error(text, 0)
end

local function syntax_error(ls: lex_state, message: string): never
	return lex_error(ls, message, ls.token)
end

-- reading

local function next_char(ls: lex_state): number
	local pos = ls.pos + 1
	ls.pos = pos
	local c = if pos < ls.src_len then buffer_readu8(ls.src, pos) else eoz
	ls.current = c
	return c
end

local function is_newline(c: number): boolean
	return c == byte_newline or c == byte_return
end

local function increment_line(ls: lex_state)
	local old = ls.current
	next_char(ls) -- skip \n or \r
	if is_newline(ls.current) and ls.current ~= old then
		next_char(ls) -- skip \n\r or \r\n
	end
	ls.line += 1
	if ls.line >= max_lines then
		syntax_error(ls, "chunk has too many lines")
	end
end

-- scratch buffer, used when a string literal needs rewriting (escapes, newlines)

local function scratch_reserve(ls: lex_state, extra: number)
	local needed = ls.scratch_len + extra
	local capacity = buffer_len(ls.scratch)
	if needed > capacity then
		local grown = buffer_create(math.max(needed, capacity * 2))
		buffer_copy(grown, 0, ls.scratch, 0, ls.scratch_len)
		ls.scratch = grown
	end
end

local function scratch_byte(ls: lex_state, c: number)
	scratch_reserve(ls, 1)
	buffer_writeu8(ls.scratch, ls.scratch_len, c)
	ls.scratch_len += 1
end

local function scratch_range(ls: lex_state, start: number, count: number)
	if count <= 0 then
		return
	end
	scratch_reserve(ls, count)
	buffer_copy(ls.scratch, ls.scratch_len, ls.src, start, count)
	ls.scratch_len += count
end

local function scratch_take(ls: lex_state): string
	local text = buffer_readstring(ls.scratch, 0, ls.scratch_len)
	ls.scratch_len = 0
	return text
end

-- numbers

local function read_numeral(ls: lex_state): number
	local start = ls.token_start
	local c = ls.current
	while has_class(c, class_digit) or c == byte_dot do
		c = next_char(ls)
	end
	if c == byte_e_lower or c == byte_e_upper then
		c = next_char(ls)
		if c == byte_plus or c == byte_minus then
			c = next_char(ls)
		end
	end
	while has_class(c, class_alnum) do
		c = next_char(ls)
	end
	local text = buffer_readstring(ls.src, start, ls.pos - start)
	local value = tonumber(text)
	if value == nil then
		lex_error(ls, "malformed number", tk.number)
	end
	return value :: number
end

-- long strings / comments

-- counts '=' in a [==[ or ]==] delimiter, returns -1 - count when it is not one
local function skip_separator(ls: lex_state): number
	local delimiter = ls.current
	local count = 0
	local c = next_char(ls)
	while c == byte_equals do
		c = next_char(ls)
		count += 1
	end
	return if c == delimiter then count else -count - 1
end

local function read_long_string(ls: lex_state, is_string: boolean, separator: number): string?
	next_char(ls) -- skip second [
	if is_newline(ls.current) then
		increment_line(ls)
	end
	ls.scratch_len = 0
	local run_start = ls.pos

	while true do
		local c = ls.current
		if c == eoz then
			lex_error(ls, if is_string then "unfinished long string" else "unfinished long comment", tk.eos)
		elseif c == byte_close_bracket then
			local run_end = ls.pos
			if skip_separator(ls) == separator then
				next_char(ls) -- skip second ]
				if is_string then
					scratch_range(ls, run_start, run_end - run_start)
					return scratch_take(ls)
				end
				return nil
			end
		elseif c == byte_open_bracket then
			if skip_separator(ls) == separator and separator == 0 then
				lex_error(ls, "nesting of [[...]] is deprecated", byte_open_bracket)
			end
		elseif is_newline(c) then
			if is_string then
				scratch_range(ls, run_start, ls.pos - run_start)
				scratch_byte(ls, byte_newline)
			end
			increment_line(ls)
			run_start = ls.pos
		else
			next_char(ls)
		end
	end
end

-- quoted strings

const escapes: { [number]: number } = table.freeze({
	[97] = 7, -- \a
	[98] = 8, -- \b
	[102] = 12, -- \f
	[110] = 10, -- \n
	[114] = 13, -- \r
	[116] = 9, -- \t
	[118] = 11, -- \v
})

local function read_string(ls: lex_state, delimiter: number): string
	local src = ls.src
	ls.scratch_len = 0
	local c = next_char(ls) -- skip delimiter
	local run_start = ls.pos

	while c ~= delimiter do
		if c == eoz then
			lex_error(ls, "unfinished string", tk.eos)
		elseif is_newline(c) then
			lex_error(ls, "unfinished string", tk.string)
		elseif c == byte_backslash then
			scratch_range(ls, run_start, ls.pos - run_start)
			c = next_char(ls) -- skip backslash
			local mapped = escapes[c]
			if mapped then
				scratch_byte(ls, mapped)
				c = next_char(ls)
			elseif is_newline(c) then
				scratch_byte(ls, byte_newline)
				increment_line(ls)
				c = ls.current
			elseif c == eoz then
				continue -- reported on the next pass
			elseif has_class(c, class_digit) then
				local value = 0
				local digits = 0
				repeat
					value = value * 10 + (c - 48)
					c = next_char(ls)
					digits += 1
				until digits >= 3 or not has_class(c, class_digit)
				if value > 255 then
					lex_error(ls, "escape sequence too large", tk.string)
				end
				scratch_byte(ls, value)
			else
				scratch_byte(ls, c) -- \\ \" \' and unknown escapes keep the character
				c = next_char(ls)
			end
			run_start = ls.pos
		else
			c = next_char(ls)
		end
	end

	local text
	if ls.scratch_len == 0 then
		text = buffer_readstring(src, run_start, ls.pos - run_start) -- fast path, no escapes
	else
		scratch_range(ls, run_start, ls.pos - run_start)
		text = scratch_take(ls)
	end
	next_char(ls) -- skip closing delimiter
	return text
end

-- interpolated strings
-- the token value is a list alternating literal text and expressions:
-- { "text", { source = "expr", line = n }, "text", ... } (always starts and
-- ends with text). the parser compiles each expression source separately.

export type interpolation_part = string | { source: string, line: number }

local function read_escape(ls: lex_state): number
	-- current is the character after a backslash, returns the next current
	local c = ls.current
	local mapped = escapes[c]
	if mapped then
		scratch_byte(ls, mapped)
		return next_char(ls)
	elseif is_newline(c) then
		scratch_byte(ls, byte_newline)
		increment_line(ls)
		return ls.current
	elseif c == eoz then
		return c
	elseif has_class(c, class_digit) then
		local value = 0
		local digits = 0
		repeat
			value = value * 10 + (c - 48)
			c = next_char(ls)
			digits += 1
		until digits >= 3 or not has_class(c, class_digit)
		if value > 255 then
			lex_error(ls, "escape sequence too large", tk.string)
		end
		scratch_byte(ls, value)
		return c
	end
	scratch_byte(ls, c) -- \\ \` \{ and unknown escapes keep the character
	return next_char(ls)
end

local function read_interpolated(ls: lex_state): { interpolation_part }
	local parts: { interpolation_part } = {}
	ls.scratch_len = 0
	local c = next_char(ls) -- skip the opening backtick
	local run_start = ls.pos

	while c ~= byte_backtick do
		if c == eoz then
			lex_error(ls, "unfinished string", tk.eos)
		elseif is_newline(c) then
			lex_error(ls, "unfinished string", tk.string)
		elseif c == byte_backslash then
			scratch_range(ls, run_start, ls.pos - run_start)
			next_char(ls)
			c = read_escape(ls)
			run_start = ls.pos
		elseif c == byte_brace_open then
			scratch_range(ls, run_start, ls.pos - run_start)
			table.insert(parts, scratch_take(ls))

			-- find the matching brace, skipping over nested quoted strings
			local expression_start = ls.pos + 1
			local expression_line = ls.line
			local depth = 1
			c = next_char(ls)
			while true do
				if c == eoz or is_newline(c) then
					lex_error(ls, "unfinished string", tk.eos)
				elseif c == byte_brace_open then
					depth += 1
				elseif c == byte_brace_close then
					depth -= 1
					if depth == 0 then
						break
					end
				elseif c == byte_double_quote or c == byte_single_quote then
					local quote = c
					c = next_char(ls)
					while c ~= quote do
						if c == eoz or is_newline(c) then
							lex_error(ls, "unfinished string", tk.eos)
						elseif c == byte_backslash then
							next_char(ls)
						end
						c = next_char(ls)
					end
				end
				c = next_char(ls)
			end

			local source = buffer_readstring(ls.src, expression_start, ls.pos - expression_start)
			if string.match(source, "^%s*$") then
				lex_error(ls, "malformed interpolated string, expected expression inside '{}'", tk.string)
			end
			table.insert(parts, { source = source, line = expression_line })
			c = next_char(ls) -- skip the closing brace
			run_start = ls.pos
		else
			c = next_char(ls)
		end
	end

	scratch_range(ls, run_start, ls.pos - run_start)
	table.insert(parts, scratch_take(ls))
	next_char(ls) -- skip the closing backtick
	return parts
end

-- main scanner, returns the token id and its semantic value

local function scan(ls: lex_state): (number, any)
	while true do
		local c = ls.current
		ls.token_start = ls.pos

		if c == eoz then
			return tk.eos, nil
		elseif is_newline(c) then
			increment_line(ls)
		elseif has_class(c, class_space) then
			next_char(ls)
		elseif has_class(c, class_alpha) then
			local start = ls.pos
			repeat
				c = next_char(ls)
			until not has_class(c, class_alnum)
			local text = buffer_readstring(ls.src, start, ls.pos - start)
			local keyword = keywords[text]
			if keyword then
				return keyword, nil
			end
			return tk.name, text
		elseif has_class(c, class_digit) then
			return tk.number, read_numeral(ls)
		elseif c == byte_minus then
			c = next_char(ls)
			if c ~= byte_minus then
				return byte_minus, nil
			end
			-- comment
			c = next_char(ls)
			local separator = -1
			if c == byte_open_bracket then
				separator = skip_separator(ls)
			end
			if separator >= 0 then
				read_long_string(ls, false, separator)
			else
				c = ls.current
				while not is_newline(c) and c ~= eoz do
					c = next_char(ls)
				end
			end
		elseif c == byte_open_bracket then
			local separator = skip_separator(ls)
			if separator >= 0 then
				return tk.string, read_long_string(ls, true, separator)
			elseif separator == -1 then
				return byte_open_bracket, nil
			end
			lex_error(ls, "invalid long string delimiter", tk.string)
		elseif c == byte_equals then
			if next_char(ls) ~= byte_equals then
				return byte_equals, nil
			end
			next_char(ls)
			return tk.eq, nil
		elseif c == byte_less then
			if next_char(ls) ~= byte_equals then
				return byte_less, nil
			end
			next_char(ls)
			return tk.le, nil
		elseif c == byte_greater then
			if next_char(ls) ~= byte_equals then
				return byte_greater, nil
			end
			next_char(ls)
			return tk.ge, nil
		elseif c == byte_tilde then
			if next_char(ls) ~= byte_equals then
				return byte_tilde, nil
			end
			next_char(ls)
			return tk.ne, nil
		elseif c == byte_double_quote or c == byte_single_quote then
			return tk.string, read_string(ls, c)
		elseif c == byte_backtick then
			return tk.interpolated, read_interpolated(ls)
		elseif c == byte_dot then
			c = next_char(ls)
			if c == byte_dot then
				if next_char(ls) == byte_dot then
					next_char(ls)
					return tk.dots, nil
				end
				return tk.concat, nil
			elseif has_class(c, class_digit) then
				return tk.number, read_numeral(ls)
			end
			return byte_dot, nil
		else
			next_char(ls)
			return c, nil -- single character token
		end
	end
end

-- public api

local function new(source: string, chunk_name: string): lex_state
	local src = buffer.fromstring(source)
	local ls: lex_state = {
		src = src,
		src_len = buffer_len(src),
		pos = -1,
		current = eoz,
		line = 1,
		last_line = 1,

		token = tk.eos,
		seminfo = nil,
		token_start = 0,
		ahead_token = tk.eos,
		ahead_seminfo = nil,

		scratch = buffer_create(64),
		scratch_len = 0,

		chunk_id = chunk_id(chunk_name),
		level = 0,
		fs = nil,
	}
	next_char(ls)
	return ls
end

local function advance(ls: lex_state)
	ls.last_line = ls.line
	if ls.ahead_token ~= tk.eos then
		ls.token = ls.ahead_token
		ls.seminfo = ls.ahead_seminfo
		ls.ahead_token = tk.eos
	else
		ls.token, ls.seminfo = scan(ls)
	end
end

local function lookahead(ls: lex_state)
	ls.ahead_token, ls.ahead_seminfo = scan(ls)
end

return table.freeze({
	tk = tk,
	new = new,
	advance = advance,
	lookahead = lookahead,
	chunk_id = chunk_id,
	token_to_string = token_to_string,
	lex_error = lex_error,
	syntax_error = syntax_error,
})
