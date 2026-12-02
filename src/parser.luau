--!strict
--!optimize 2
--[[
	vlua.parser
	recursive descent lua 5.1 parser (a port of lparser.c). it drives the code
	generator directly and returns a ready to run prototype, no bytecode string
	round trip is involved.
]]

const types = require(script.Parent.types)
const opcodes = require(script.Parent.opcodes)
const lexer = require(script.Parent.lexer)
const code = require(script.Parent.code)

type proto = types.proto
type lex_state = lexer.lex_state
type expdesc = code.expdesc
type block = code.block
type func_state = code.func_state

local tk = lexer.tk
local op = opcodes.op
local kind = code.kind
local opr = code.opr
local advance = lexer.advance
local syntax_error = lexer.syntax_error
local new_exp = code.new_exp
local init_exp = code.init_exp

const no_jump = code.no_jump
const multret = code.multret
const max_vars = 200
const max_upvalues = 60
const max_levels = 200
const max_int = 2147483645
const unary_priority = 8

const byte_paren_open = 40
const byte_paren_close = 41
const byte_comma = 44
const byte_dot = 46
const byte_colon = 58
const byte_semicolon = 59
const byte_equals = 61
const byte_bracket_open = 91
const byte_bracket_close = 93
const byte_brace_open = 123
const byte_brace_close = 125
const byte_plus = 43
const byte_minus = 45
const byte_star = 42
const byte_slash = 47
const byte_percent = 37
const byte_caret = 94
const byte_hash = 35
const byte_less = 60
const byte_greater = 62

-- left / right binding power per binary operator (indexed by opr)
const priority_left: { [number]: number } = table.freeze({
	[opr.add] = 6, [opr.sub] = 6, [opr.mul] = 7, [opr.div] = 7, [opr.mod] = 7,
	[opr.pow] = 10, [opr.concat] = 5,
	[opr.ne] = 3, [opr.eq] = 3, [opr.lt] = 3, [opr.le] = 3, [opr.gt] = 3, [opr.ge] = 3,
	[opr["and"]] = 2, [opr["or"]] = 1,
})

const priority_right: { [number]: number } = table.freeze({
	[opr.add] = 6, [opr.sub] = 6, [opr.mul] = 7, [opr.div] = 7, [opr.mod] = 7,
	[opr.pow] = 9, [opr.concat] = 4, -- right associative
	[opr.ne] = 3, [opr.eq] = 3, [opr.lt] = 3, [opr.le] = 3, [opr.gt] = 3, [opr.ge] = 3,
	[opr["and"]] = 2, [opr["or"]] = 1,
})

const binary_ops: { [number]: number } = table.freeze({
	[byte_plus] = opr.add,
	[byte_minus] = opr.sub,
	[byte_star] = opr.mul,
	[byte_slash] = opr.div,
	[byte_percent] = opr.mod,
	[byte_caret] = opr.pow,
	[tk.concat] = opr.concat,
	[tk.ne] = opr.ne,
	[tk.eq] = opr.eq,
	[byte_less] = opr.lt,
	[tk.le] = opr.le,
	[byte_greater] = opr.gt,
	[tk.ge] = opr.ge,
	[tk["and"]] = opr["and"],
	[tk["or"]] = opr["or"],
})

const unary_ops: { [number]: number } = table.freeze({
	[tk["not"]] = opr["not"],
	[byte_minus] = opr.minus,
	[byte_hash] = opr.len,
})

-- forward declarations
local expr, chunk, body

-- helpers

local function error_expected(ls: lex_state, token: number): never
	return syntax_error(ls, string.format("'%s' expected", lexer.token_to_string(token)))
end

local function error_limit(fs: func_state, limit: number, what: string): never
	local where = if fs.proto.line_defined == 0
		then "main function"
		else string.format("function at line %d", fs.proto.line_defined)
	return lexer.lex_error(fs.ls, string.format("%s has more than %d %s", where, limit, what))
end

local function check_limit(fs: func_state, value: number, limit: number, what: string)
	if value > limit then
		error_limit(fs, limit, what)
	end
end

local function test_next(ls: lex_state, token: number): boolean
	if ls.token == token then
		advance(ls)
		return true
	end
	return false
end

local function check(ls: lex_state, token: number)
	if ls.token ~= token then
		error_expected(ls, token)
	end
end

local function check_next(ls: lex_state, token: number)
	check(ls, token)
	advance(ls)
end

local function check_condition(ls: lex_state, condition: boolean, message: string)
	if not condition then
		syntax_error(ls, message)
	end
end

local function check_match(ls: lex_state, what: number, who: number, where: number)
	if not test_next(ls, what) then
		if where == ls.line then
			error_expected(ls, what)
		end
		syntax_error(
			ls,
			string.format(
				"'%s' expected (to close '%s' at line %d)",
				lexer.token_to_string(what),
				lexer.token_to_string(who),
				where
			)
		)
	end
end

local function check_name(ls: lex_state): string
	check(ls, tk.name)
	local name = ls.seminfo :: string
	advance(ls)
	return name
end

local function code_string(ls: lex_state, e: expdesc, s: string)
	init_exp(e, kind.k, code.string_k(ls.fs, s))
end

local function name_constant(ls: lex_state, e: expdesc)
	code_string(ls, e, check_name(ls))
end

local function enter_level(ls: lex_state)
	ls.level += 1
	if ls.level > max_levels then
		lexer.lex_error(ls, "chunk has too many syntax levels")
	end
end

local function leave_level(ls: lex_state)
	ls.level -= 1
end

-- variables

local function new_local(ls: lex_state, name: string, n: number)
	local fs: func_state = ls.fs
	check_limit(fs, fs.nactvar + n + 1, max_vars, "local variables")
	fs.actvar[fs.nactvar + n + 1] = name
end

local function adjust_locals(ls: lex_state, count: number)
	local fs: func_state = ls.fs
	fs.nactvar += count
end

local function remove_locals(ls: lex_state, to_level: number)
	local fs: func_state = ls.fs
	fs.nactvar = to_level
end

local function index_upvalue(fs: func_state, name: string, v: expdesc): number
	local f = fs.proto
	for i = 1, f.num_upvals do
		local uv = fs.upvalues[i]
		if uv.kind == v.kind and uv.info == v.info then
			return i - 1
		end
	end
	check_limit(fs, f.num_upvals + 1, max_upvalues, "upvalues")
	f.num_upvals += 1
	f.upvalue_names[f.num_upvals] = name
	fs.upvalues[f.num_upvals] = { kind = v.kind, info = v.info }
	return f.num_upvals - 1
end

local function search_var(fs: func_state, name: string): number
	for i = fs.nactvar, 1, -1 do
		if fs.actvar[i] == name then
			return i - 1
		end
	end
	return -1
end

local function mark_upval(fs: func_state, level: number)
	local bl = fs.bl
	while bl and bl.nactvar > level do
		bl = bl.previous
	end
	if bl then
		bl.upval = true
	end
end

local function single_var_aux(fs: func_state?, name: string, var: expdesc, base: boolean): number
	if fs == nil then
		init_exp(var, kind.global, opcodes.no_reg) -- default is global
		return kind.global
	end
	local v = search_var(fs, name)
	if v >= 0 then
		init_exp(var, kind["local"], v)
		if not base then
			mark_upval(fs, v) -- local will be used as an upvalue
		end
		return kind["local"]
	end
	if single_var_aux(fs.prev, name, var, false) == kind.global then
		return kind.global
	end
	var.info = index_upvalue(fs, name, var) -- was local or upvalue above
	var.kind = kind.upval
	return kind.upval
end

local function single_var(ls: lex_state, var: expdesc)
	local name = check_name(ls)
	local fs: func_state = ls.fs
	if single_var_aux(fs, name, var, true) == kind.global then
		var.info = code.string_k(fs, name)
	end
end

local function adjust_assign(ls: lex_state, num_vars: number, num_exps: number, e: expdesc)
	local fs: func_state = ls.fs
	local extra = num_vars - num_exps
	if code.has_multret(e.kind) then
		extra += 1 -- includes the call itself
		if extra < 0 then
			extra = 0
		end
		code.set_returns(fs, e, extra)
		if extra > 1 then
			code.reserve_regs(fs, extra - 1)
		end
	else
		if e.kind ~= kind.void then
			code.exp_to_next_reg(fs, e) -- close last expression
		end
		if extra > 0 then
			local reg = fs.free_reg
			code.reserve_regs(fs, extra)
			code.code_nil(fs, reg, extra)
		end
	end
end

-- blocks

local function enter_block(fs: func_state, bl: block, is_breakable: boolean)
	bl.break_list = no_jump
	bl.is_breakable = is_breakable
	bl.nactvar = fs.nactvar
	bl.upval = false
	bl.previous = fs.bl
	fs.bl = bl
end

local function new_block(): block
	return { previous = nil, break_list = no_jump, nactvar = 0, upval = false, is_breakable = false }
end

local function leave_block(fs: func_state)
	local bl = fs.bl :: block
	fs.bl = bl.previous
	remove_locals(fs.ls, bl.nactvar)
	if bl.upval then
		code.code_abc(fs, op.close, bl.nactvar, 0, 0)
	end
	fs.free_reg = fs.nactvar -- free registers
	code.patch_to_here(fs, bl.break_list)
end

-- functions

local function new_proto(source: string): proto
	return {
		source = source,
		line_defined = 0,
		last_line_defined = 0,
		num_upvals = 0,
		num_params = 0,
		is_vararg = false,
		max_stack = 2, -- registers 0 and 1 are always valid
		code = {},
		line_info = {},
		constants = {},
		num_constants = 0,
		protos = {},
		upvalue_names = {},
		decoded = nil,
	}
end

local function open_func(ls: lex_state, source: string): func_state
	local fs: func_state = {
		proto = new_proto(source),
		prev = ls.fs,
		ls = ls,
		bl = nil,
		pc = 0,
		last_target = -1,
		jpc = no_jump,
		free_reg = 0,
		nactvar = 0,
		actvar = {},
		upvalues = {},
		constant_cache = {},
	}
	ls.fs = fs
	return fs
end

local function close_func(ls: lex_state)
	local fs: func_state = ls.fs
	remove_locals(ls, 0)
	code.ret(fs, 0, 0) -- final return
	ls.fs = fs.prev
end

local function push_closure(ls: lex_state, func: func_state, v: expdesc)
	local fs: func_state = ls.fs
	local f = fs.proto
	table.insert(f.protos, func.proto)
	init_exp(v, kind.relocable, code.code_abx(fs, op.closure, 0, #f.protos - 1))
	for i = 1, func.proto.num_upvals do
		local uv = func.upvalues[i]
		local o = if uv.kind == kind["local"] then op.move else op.getupval
		code.code_abc(fs, o, 0, uv.info, 0)
	end
end

-- expressions

local function field(ls: lex_state, v: expdesc)
	-- field -> ['.' | ':'] name
	local fs: func_state = ls.fs
	local key = new_exp(kind.void, 0)
	code.exp_to_any_reg(fs, v)
	advance(ls) -- skip the dot or colon
	name_constant(ls, key)
	code.indexed(fs, v, key)
end

local function index(ls: lex_state, v: expdesc)
	-- index -> '[' expr ']'
	advance(ls) -- skip the [
	expr(ls, v)
	code.exp_to_val(ls.fs, v)
	check_next(ls, byte_bracket_close)
end

type constructor_state = {
	v: expdesc, -- last list item read
	t: expdesc, -- table descriptor
	nh: number, -- total record elements
	na: number, -- total array elements
	to_store: number, -- array elements pending
}

local function record_field(ls: lex_state, cc: constructor_state)
	-- record_field -> (name | '[' expr ']') = expr
	local fs: func_state = ls.fs
	local reg = fs.free_reg
	local key = new_exp(kind.void, 0)
	local value = new_exp(kind.void, 0)
	if ls.token == tk.name then
		check_limit(fs, cc.nh, max_int, "items in a constructor")
		name_constant(ls, key)
	else
		index(ls, key)
	end
	cc.nh += 1
	check_next(ls, byte_equals)
	local rk_key = code.exp_to_rk(fs, key)
	expr(ls, value)
	code.code_abc(fs, op.settable, cc.t.info, rk_key, code.exp_to_rk(fs, value))
	fs.free_reg = reg -- free registers
end

local function close_list_field(fs: func_state, cc: constructor_state)
	if cc.v.kind == kind.void then
		return -- there is no list item
	end
	code.exp_to_next_reg(fs, cc.v)
	cc.v.kind = kind.void
	if cc.to_store == opcodes.fields_per_flush then
		code.set_list(fs, cc.t.info, cc.na, cc.to_store) -- flush
		cc.to_store = 0
	end
end

local function last_list_field(fs: func_state, cc: constructor_state)
	if cc.to_store == 0 then
		return
	end
	if code.has_multret(cc.v.kind) then
		code.set_multret(fs, cc.v)
		code.set_list(fs, cc.t.info, cc.na, multret)
		cc.na -= 1 -- do not count the last expression (unknown amount)
	else
		if cc.v.kind ~= kind.void then
			code.exp_to_next_reg(fs, cc.v)
		end
		code.set_list(fs, cc.t.info, cc.na, cc.to_store)
	end
end

local function list_field(ls: lex_state, cc: constructor_state)
	expr(ls, cc.v)
	check_limit(ls.fs, cc.na, max_int, "items in a constructor")
	cc.na += 1
	cc.to_store += 1
end

local function constructor(ls: lex_state, t: expdesc)
	local fs: func_state = ls.fs
	local line = ls.line
	local pc = code.code_abc(fs, op.newtable, 0, 0, 0)
	local cc: constructor_state = { v = new_exp(kind.void, 0), t = t, nh = 0, na = 0, to_store = 0 }
	init_exp(t, kind.relocable, pc)
	code.exp_to_next_reg(fs, t) -- fix it at stack top
	check_next(ls, byte_brace_open)
	repeat
		if ls.token == byte_brace_close then
			break
		end
		close_list_field(fs, cc)
		if ls.token == tk.name then -- may be a list or a record field
			lexer.lookahead(ls)
			if ls.ahead_token ~= byte_equals then
				list_field(ls, cc)
			else
				record_field(ls, cc)
			end
		elseif ls.token == byte_bracket_open then
			record_field(ls, cc)
		else
			list_field(ls, cc)
		end
	until not (test_next(ls, byte_comma) or test_next(ls, byte_semicolon))
	check_match(ls, byte_brace_close, byte_brace_open, line)
	last_list_field(fs, cc)
	local instructions = fs.proto.code
	local i = instructions[pc + 1]
	i = opcodes.set_b(i, opcodes.int_to_fb(cc.na)) -- initial array size
	i = opcodes.set_c(i, opcodes.int_to_fb(cc.nh)) -- initial hash size
	instructions[pc + 1] = i
end

local function parameter_list(ls: lex_state)
	-- parameter_list -> [ param { ',' param } ]
	local fs: func_state = ls.fs
	local f = fs.proto
	local num_params = 0
	f.is_vararg = false
	if ls.token ~= byte_paren_close then
		repeat
			if ls.token == tk.name then
				new_local(ls, check_name(ls), num_params)
				num_params += 1
			elseif ls.token == tk.dots then
				advance(ls)
				f.is_vararg = true
			else
				syntax_error(ls, "<name> or '...' expected")
			end
		until f.is_vararg or not test_next(ls, byte_comma)
	end
	adjust_locals(ls, num_params)
	f.num_params = fs.nactvar
	code.reserve_regs(fs, fs.nactvar) -- reserve registers for parameters
end

function body(ls: lex_state, e: expdesc, need_self: boolean, line: number)
	-- body -> '(' parameter_list ')' chunk end
	local new_fs = open_func(ls, ls.fs.proto.source)
	new_fs.proto.line_defined = line
	check_next(ls, byte_paren_open)
	if need_self then
		new_local(ls, "self", 0)
		adjust_locals(ls, 1)
	end
	parameter_list(ls)
	check_next(ls, byte_paren_close)
	chunk(ls)
	new_fs.proto.last_line_defined = ls.line
	check_match(ls, tk["end"], tk["function"], line)
	close_func(ls)
	push_closure(ls, new_fs, e)
end

local function expression_list(ls: lex_state, v: expdesc): number
	-- expression_list -> expr { ',' expr }
	local n = 1
	expr(ls, v)
	while test_next(ls, byte_comma) do
		code.exp_to_next_reg(ls.fs, v)
		expr(ls, v)
		n += 1
	end
	return n
end

local function call_args(ls: lex_state, f: expdesc)
	local fs: func_state = ls.fs
	local args = new_exp(kind.void, 0)
	local line = ls.line
	local token = ls.token
	if token == byte_paren_open then
		if line ~= ls.last_line then
			syntax_error(ls, "ambiguous syntax (function call x new statement)")
		end
		advance(ls)
		if ls.token == byte_paren_close then
			args.kind = kind.void
		else
			expression_list(ls, args)
			code.set_multret(fs, args)
		end
		check_match(ls, byte_paren_close, byte_paren_open, line)
	elseif token == byte_brace_open then
		constructor(ls, args)
	elseif token == tk.string then
		code_string(ls, args, ls.seminfo :: string)
		advance(ls) -- must use seminfo before advancing
	else
		syntax_error(ls, "function arguments expected")
	end
	local base = f.info -- base register for the call
	local num_params
	if code.has_multret(args.kind) then
		num_params = multret -- open call
	else
		if args.kind ~= kind.void then
			code.exp_to_next_reg(fs, args) -- close last argument
		end
		num_params = fs.free_reg - (base + 1)
	end
	init_exp(f, kind.call, code.code_abc(fs, op.call, base, num_params + 1, 2))
	code.fix_line(fs, line)
	fs.free_reg = base + 1 -- the call leaves one result unless changed later
end

local function prefix_expression(ls: lex_state, v: expdesc)
	-- prefix_expression -> name | '(' expr ')'
	if ls.token == byte_paren_open then
		local line = ls.line
		advance(ls)
		expr(ls, v)
		check_match(ls, byte_paren_close, byte_paren_open, line)
		code.discharge_vars(ls.fs, v)
	elseif ls.token == tk.name then
		single_var(ls, v)
	else
		syntax_error(ls, "unexpected symbol")
	end
end

local function primary_expression(ls: lex_state, v: expdesc)
	-- primary_expression -> prefix_expression { '.' name | '[' expr ']' | ':' name args | args }
	local fs: func_state = ls.fs
	prefix_expression(ls, v)
	while true do
		local token = ls.token
		if token == byte_dot then
			field(ls, v)
		elseif token == byte_bracket_open then
			local key = new_exp(kind.void, 0)
			code.exp_to_any_reg(fs, v)
			index(ls, key)
			code.indexed(fs, v, key)
		elseif token == byte_colon then
			local key = new_exp(kind.void, 0)
			advance(ls)
			name_constant(ls, key)
			code.code_self(fs, v, key)
			call_args(ls, v)
		elseif token == byte_paren_open or token == tk.string or token == byte_brace_open then
			code.exp_to_next_reg(fs, v)
			call_args(ls, v)
		else
			return
		end
	end
end

-- `a {b} c` compiles to "a " .. tostring(b) .. " c", like luau
local function interpolated_string(ls: lex_state, v: expdesc)
	local fs: func_state = ls.fs
	local parts = ls.seminfo :: { lexer.interpolation_part }
	if #parts == 1 then
		code_string(ls, v, parts[1] :: string)
		return
	end

	local base = fs.free_reg
	local count = 0
	for _, part in parts do
		if type(part) == "string" then
			if part ~= "" then
				local text = new_exp(kind.void, 0)
				code_string(ls, text, part)
				code.exp_to_next_reg(fs, text)
				count += 1
			end
		else
			-- tostring(expr) in the next register
			local func_reg = fs.free_reg
			local func = new_exp(kind.global, code.string_k(fs, "tostring"))
			code.exp_to_next_reg(fs, func)

			-- the expression source is parsed with its own lexer, sharing this function
			local sub = lexer.new(part.source, "=" .. ls.chunk_id)
			sub.fs = fs
			sub.line = part.line
			sub.last_line = part.line
			sub.level = ls.level
			advance(sub)
			local argument = new_exp(kind.void, 0)
			expr(sub, argument)
			check(sub, tk.eos)
			code.exp_to_next_reg(fs, argument)

			code.code_abc(fs, op.call, func_reg, 2, 2)
			fs.free_reg = func_reg + 1
			count += 1
		end
	end

	if count == 1 then
		init_exp(v, kind.nonreloc, base)
	else
		init_exp(v, kind.relocable, code.code_abc(fs, op.concat, 0, base, base + count - 1))
		fs.free_reg = base
	end
end

local function simple_expression(ls: lex_state, v: expdesc)
	-- simple_expression -> number | string | nil | true | false | ... | constructor | function body | primary_expression
	local token = ls.token
	if token == tk.number then
		init_exp(v, kind.knum, 0)
		v.nval = ls.seminfo :: number
	elseif token == tk.string then
		code_string(ls, v, ls.seminfo :: string)
	elseif token == tk.interpolated then
		interpolated_string(ls, v)
	elseif token == tk["nil"] then
		init_exp(v, kind["nil"], 0)
	elseif token == tk["true"] then
		init_exp(v, kind["true"], 0)
	elseif token == tk["false"] then
		init_exp(v, kind["false"], 0)
	elseif token == tk.dots then
		local fs: func_state = ls.fs
		check_condition(ls, fs.proto.is_vararg, "cannot use '...' outside a vararg function")
		init_exp(v, kind.vararg, code.code_abc(fs, op.vararg, 0, 1, 0))
	elseif token == byte_brace_open then
		constructor(ls, v)
		return
	elseif token == tk["function"] then
		advance(ls)
		body(ls, v, false, ls.line)
		return
	else
		primary_expression(ls, v)
		return
	end
	advance(ls)
end

local function sub_expression(ls: lex_state, v: expdesc, limit: number): number
	enter_level(ls)
	local unary = unary_ops[ls.token]
	if unary then
		advance(ls)
		sub_expression(ls, v, unary_priority)
		code.prefix(ls.fs, unary, v)
	else
		simple_expression(ls, v)
	end
	-- expand while operators bind tighter than the limit
	local o = binary_ops[ls.token] or opr.none
	while o ~= opr.none and priority_left[o] > limit do
		local v2 = new_exp(kind.void, 0)
		advance(ls)
		code.infix(ls.fs, o, v)
		local next_op = sub_expression(ls, v2, priority_right[o])
		code.postfix(ls.fs, o, v, v2)
		o = next_op
	end
	leave_level(ls)
	return o -- first untreated operator
end

function expr(ls: lex_state, v: expdesc)
	sub_expression(ls, v, 0)
end

-- statements

local function block_follow(token: number): boolean
	return token == tk["else"] or token == tk["elseif"] or token == tk["end"] or token == tk["until"] or token == tk.eos
end

local function block(ls: lex_state)
	local fs: func_state = ls.fs
	local bl = new_block()
	enter_block(fs, bl, false)
	chunk(ls)
	leave_block(fs)
end

type assign_target = { prev: assign_target?, v: expdesc }

-- a local being assigned may also be used as a table or index earlier in the
-- same assignment, if so those uses are redirected to a safe copy
local function check_conflict(ls: lex_state, target: assign_target?, v: expdesc)
	local fs: func_state = ls.fs
	local extra = fs.free_reg
	local conflict = false
	while target do
		local t = target.v
		if t.kind == kind.indexed then
			if t.info == v.info then
				conflict = true
				t.info = extra
			end
			if t.aux == v.info then
				conflict = true
				t.aux = extra
			end
		end
		target = target.prev
	end
	if conflict then
		code.code_abc(fs, op.move, fs.free_reg, v.info, 0) -- make the copy
		code.reserve_regs(fs, 1)
	end
end

local function assignment(ls: lex_state, target: assign_target, num_vars: number)
	local e = new_exp(kind.void, 0)
	local k = target.v.kind
	check_condition(ls, k >= kind["local"] and k <= kind.indexed, "syntax error")
	if test_next(ls, byte_comma) then
		local next_target: assign_target = { prev = target, v = new_exp(kind.void, 0) }
		primary_expression(ls, next_target.v)
		if next_target.v.kind == kind["local"] then
			check_conflict(ls, target, next_target.v)
		end
		check_limit(ls.fs, num_vars, max_levels - ls.level, "variables in assignment")
		assignment(ls, next_target, num_vars + 1)
	else
		check_next(ls, byte_equals)
		local num_exps = expression_list(ls, e)
		if num_exps ~= num_vars then
			adjust_assign(ls, num_vars, num_exps, e)
			if num_exps > num_vars then
				ls.fs.free_reg -= num_exps - num_vars -- remove extra values
			end
		else
			code.set_one_ret(ls.fs, e) -- close last expression
			code.store_var(ls.fs, target.v, e)
			return
		end
	end
	init_exp(e, kind.nonreloc, ls.fs.free_reg - 1) -- default assignment
	code.store_var(ls.fs, target.v, e)
end

local function condition(ls: lex_state): number
	local v = new_exp(kind.void, 0)
	expr(ls, v)
	if v.kind == kind["nil"] then
		v.kind = kind["false"] -- all falses are equal here
	end
	code.go_if_true(ls.fs, v)
	return v.f
end

local function break_statement(ls: lex_state)
	local fs: func_state = ls.fs
	local bl = fs.bl
	local upval = false
	while bl and not bl.is_breakable do
		upval = upval or bl.upval
		bl = bl.previous
	end
	if not bl then
		syntax_error(ls, "no loop to break")
	end
	local loop = bl :: block
	if upval then
		code.code_abc(fs, op.close, loop.nactvar, 0, 0)
	end
	loop.break_list = code.concat(fs, loop.break_list, code.jump(fs))
end

local function while_statement(ls: lex_state, line: number)
	-- while_statement -> while condition do block end
	local fs: func_state = ls.fs
	local bl = new_block()
	advance(ls) -- skip while
	local while_init = code.get_label(fs)
	local cond_exit = condition(ls)
	enter_block(fs, bl, true)
	check_next(ls, tk["do"])
	block(ls)
	code.patch_list(fs, code.jump(fs), while_init)
	check_match(ls, tk["end"], tk["while"], line)
	leave_block(fs)
	code.patch_to_here(fs, cond_exit) -- false conditions finish the loop
end

local function repeat_statement(ls: lex_state, line: number)
	-- repeat_statement -> repeat block until condition
	local fs: func_state = ls.fs
	local repeat_init = code.get_label(fs)
	local loop_block = new_block()
	local scope_block = new_block()
	enter_block(fs, loop_block, true)
	enter_block(fs, scope_block, false)
	advance(ls) -- skip repeat
	chunk(ls)
	check_match(ls, tk["until"], tk["repeat"], line)
	local cond_exit = condition(ls) -- read condition (inside scope block)
	if not scope_block.upval then
		leave_block(fs)
		code.patch_list(fs, cond_exit, repeat_init) -- close the loop
	else
		break_statement(ls) -- if condition then break
		code.patch_to_here(fs, cond_exit) -- else...
		leave_block(fs)
		code.patch_list(fs, code.jump(fs), repeat_init) -- and repeat
	end
	leave_block(fs)
end

local function exp1(ls: lex_state)
	local e = new_exp(kind.void, 0)
	expr(ls, e)
	code.exp_to_next_reg(ls.fs, e)
end

local function for_body(ls: lex_state, base: number, line: number, num_vars: number, is_numeric: boolean)
	-- for_body -> do block
	local fs: func_state = ls.fs
	local bl = new_block()
	adjust_locals(ls, 3) -- control variables
	check_next(ls, tk["do"])
	local prep = if is_numeric then code.code_asbx(fs, op.forprep, base, no_jump) else code.jump(fs)
	enter_block(fs, bl, false) -- scope for declared variables
	adjust_locals(ls, num_vars)
	code.reserve_regs(fs, num_vars)
	block(ls)
	leave_block(fs)
	code.patch_to_here(fs, prep)
	local end_for = if is_numeric
		then code.code_asbx(fs, op.forloop, base, no_jump)
		else code.code_abc(fs, op.tforloop, base, 0, num_vars)
	code.fix_line(fs, line) -- pretend the loop starts at the for
	code.patch_list(fs, if is_numeric then end_for else code.jump(fs), prep + 1)
end

local function for_numeric(ls: lex_state, var_name: string, line: number)
	-- for_numeric -> name = exp1, exp1 [, exp1] for_body
	local fs: func_state = ls.fs
	local base = fs.free_reg
	new_local(ls, "(for index)", 0)
	new_local(ls, "(for limit)", 1)
	new_local(ls, "(for step)", 2)
	new_local(ls, var_name, 3)
	check_next(ls, byte_equals)
	exp1(ls) -- initial value
	check_next(ls, byte_comma)
	exp1(ls) -- limit
	if test_next(ls, byte_comma) then
		exp1(ls) -- optional step
	else
		code.code_abx(fs, op.loadk, fs.free_reg, code.number_k(fs, 1)) -- default step
		code.reserve_regs(fs, 1)
	end
	for_body(ls, base, line, 1, true)
end

local function for_generic(ls: lex_state, index_name: string)
	-- for_generic -> name { ',' name } in expression_list for_body
	local fs: func_state = ls.fs
	local e = new_exp(kind.void, 0)
	local base = fs.free_reg
	new_local(ls, "(for generator)", 0)
	new_local(ls, "(for state)", 1)
	new_local(ls, "(for control)", 2)
	new_local(ls, index_name, 3)
	local num_vars = 4
	while test_next(ls, byte_comma) do
		new_local(ls, check_name(ls), num_vars)
		num_vars += 1
	end
	check_next(ls, tk["in"])
	local line = ls.line
	adjust_assign(ls, 3, expression_list(ls, e), e)
	code.check_stack(fs, 3) -- extra space to call the generator
	for_body(ls, base, line, num_vars - 3, false)
end

local function for_statement(ls: lex_state, line: number)
	-- for_statement -> for (for_numeric | for_generic) end
	local fs: func_state = ls.fs
	local bl = new_block()
	enter_block(fs, bl, true) -- scope for loop and control variables
	advance(ls) -- skip for
	local var_name = check_name(ls)
	if ls.token == byte_equals then
		for_numeric(ls, var_name, line)
	elseif ls.token == byte_comma or ls.token == tk["in"] then
		for_generic(ls, var_name)
	else
		syntax_error(ls, "'=' or 'in' expected")
	end
	check_match(ls, tk["end"], tk["for"], line)
	leave_block(fs) -- break jumps here
end

local function test_then_block(ls: lex_state): number
	-- test_then_block -> [if | elseif] condition then block
	advance(ls) -- skip if or elseif
	local cond_exit = condition(ls)
	check_next(ls, tk["then"])
	block(ls)
	return cond_exit
end

local function if_statement(ls: lex_state, line: number)
	-- if_statement -> if cond then block { elseif cond then block } [ else block ] end
	local fs: func_state = ls.fs
	local escape_list = no_jump
	local false_list = test_then_block(ls)
	while ls.token == tk["elseif"] do
		escape_list = code.concat(fs, escape_list, code.jump(fs))
		code.patch_to_here(fs, false_list)
		false_list = test_then_block(ls)
	end
	if ls.token == tk["else"] then
		escape_list = code.concat(fs, escape_list, code.jump(fs))
		code.patch_to_here(fs, false_list)
		advance(ls) -- skip else (after patch, for correct line info)
		block(ls)
	else
		escape_list = code.concat(fs, escape_list, false_list)
	end
	code.patch_to_here(fs, escape_list)
	check_match(ls, tk["end"], tk["if"], line)
end

local function local_function(ls: lex_state)
	local fs: func_state = ls.fs
	local v = new_exp(kind["local"], fs.free_reg)
	local b = new_exp(kind.void, 0)
	new_local(ls, check_name(ls), 0)
	code.reserve_regs(fs, 1)
	adjust_locals(ls, 1)
	body(ls, b, false, ls.line)
	code.store_var(fs, v, b)
end

local function local_statement(ls: lex_state)
	-- local_statement -> local name { ',' name } [ '=' expression_list ]
	local num_vars = 0
	local num_exps
	local e = new_exp(kind.void, 0)
	repeat
		new_local(ls, check_name(ls), num_vars)
		num_vars += 1
	until not test_next(ls, byte_comma)
	if test_next(ls, byte_equals) then
		num_exps = expression_list(ls, e)
	else
		e.kind = kind.void
		num_exps = 0
	end
	adjust_assign(ls, num_vars, num_exps, e)
	adjust_locals(ls, num_vars)
end

local function function_name(ls: lex_state, v: expdesc): boolean
	-- function_name -> name { field } [ ':' name ]
	single_var(ls, v)
	while ls.token == byte_dot do
		field(ls, v)
	end
	if ls.token == byte_colon then
		field(ls, v)
		return true
	end
	return false
end

local function function_statement(ls: lex_state, line: number)
	-- function_statement -> function function_name body
	local v = new_exp(kind.void, 0)
	local b = new_exp(kind.void, 0)
	advance(ls) -- skip function
	local need_self = function_name(ls, v)
	body(ls, b, need_self, line)
	code.store_var(ls.fs, v, b)
	code.fix_line(ls.fs, line) -- definition happens on the first line
end

local function expression_statement(ls: lex_state)
	-- expression_statement -> call | assignment
	local fs: func_state = ls.fs
	local target: assign_target = { prev = nil, v = new_exp(kind.void, 0) }
	primary_expression(ls, target.v)
	if target.v.kind == kind.call then
		code.set_code(fs, target.v, opcodes.set_c(code.get_code(fs, target.v), 1)) -- uses no results
	else
		assignment(ls, target, 1)
	end
end

local function return_statement(ls: lex_state)
	-- return_statement -> return [ expression_list ]
	local fs: func_state = ls.fs
	local e = new_exp(kind.void, 0)
	local first, count
	advance(ls) -- skip return
	if block_follow(ls.token) or ls.token == byte_semicolon then
		first, count = 0, 0 -- return no values
	else
		count = expression_list(ls, e)
		if code.has_multret(e.kind) then
			code.set_multret(fs, e)
			if e.kind == kind.call and count == 1 then -- tail call?
				code.set_code(fs, e, opcodes.set_op(code.get_code(fs, e), op.tailcall))
			end
			first = fs.nactvar
			count = multret -- return all values
		elseif count == 1 then
			first = code.exp_to_any_reg(fs, e)
		else
			code.exp_to_next_reg(fs, e) -- values must go to the stack
			first = fs.nactvar
		end
	end
	code.ret(fs, first, count)
end

local function statement(ls: lex_state): boolean
	local line = ls.line
	local token = ls.token
	if token == tk["if"] then
		if_statement(ls, line)
	elseif token == tk["while"] then
		while_statement(ls, line)
	elseif token == tk["do"] then
		advance(ls)
		block(ls)
		check_match(ls, tk["end"], tk["do"], line)
	elseif token == tk["for"] then
		for_statement(ls, line)
	elseif token == tk["repeat"] then
		repeat_statement(ls, line)
	elseif token == tk["function"] then
		function_statement(ls, line)
	elseif token == tk["local"] then
		advance(ls)
		if test_next(ls, tk["function"]) then
			local_function(ls)
		else
			local_statement(ls)
		end
	elseif token == tk["return"] then
		return_statement(ls)
		return true -- must be the last statement
	elseif token == tk["break"] then
		advance(ls)
		break_statement(ls)
		return true -- must be the last statement
	else
		expression_statement(ls)
	end
	return false
end

function chunk(ls: lex_state)
	-- chunk -> { statement [ ';' ] }
	local is_last = false
	enter_level(ls)
	while not is_last and not block_follow(ls.token) do
		is_last = statement(ls)
		test_next(ls, byte_semicolon)
		local fs: func_state = ls.fs
		fs.free_reg = fs.nactvar -- free registers
	end
	leave_level(ls)
end

-- entry point

local function parse(source: string, chunk_name: string): proto
	local ls = lexer.new(source, chunk_name)
	local fs = open_func(ls, chunk_name)
	fs.proto.is_vararg = true -- the main function is always vararg
	advance(ls) -- read the first token
	chunk(ls)
	check(ls, tk.eos)
	close_func(ls)
	return fs.proto
end

return table.freeze({
	parse = parse,
})
