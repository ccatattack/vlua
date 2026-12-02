--!strict
--!native
--!optimize 2
--[[
	vlua.vm
	register based lua 5.1 interpreter.

	design notes
	- instructions are decoded once per prototype into flat tables with constants
	  already resolved, so the hot loop never touches bit32 or the constant table
	- registers are 1 based (slot = register + 1) so the stack lives in the array
	  part of a preallocated table, and those tables are reused per call depth
	- calls between vm closures skip the public wrapper entirely (no pcall, no
	  coroutine lookup), only calls coming from outside pay for error handling
	- step / timeout checks only run on backward jumps and function entry, and
	  only when a limit was configured
]]

const types = require(script.Parent.types)
const opcodes = require(script.Parent.opcodes)
const lexer = require(script.Parent.lexer)

type proto = types.proto
type instruction = types.instruction
type closure = types.closure
type upvalue = types.upvalue
type realm = types.realm
type context = types.context
type frame = types.frame

local table_create = table.create
local table_clear = table.clear
local table_move = table.move
local table_pack = table.pack
local unpack = table.unpack
local os_clock = os.clock
local coroutine_running = coroutine.running
local string_find = string.find
local string_match = string.match

local get_op = opcodes.get_op
local get_a = opcodes.get_a
local get_b = opcodes.get_b
local get_c = opcodes.get_c
local get_bx = opcodes.get_bx
local get_sbx = opcodes.get_sbx
local fb_to_int = opcodes.fb_to_int
local op = opcodes.op
local modes = opcodes.modes

const bit_rk = opcodes.bit_rk
const fields_per_flush = opcodes.fields_per_flush
const arg_k = opcodes.arg_k
const arg_r = opcodes.arg_r

-- closures created by the vm, used to detect vm to vm calls
local closure_records: { [any]: closure } = setmetatable({}, { __mode = "k" }) :: any

-- closure record -> callable wrapper, only filled for fenv realms. both sides
-- are weak so the pair can still be collected (the record lives in the
-- wrapper's upvalues, a strong value here would keep it alive forever)
local wrappers: { [closure]: (...any) -> ...any } = setmetatable({}, { __mode = "kv" }) :: any

-- execution context per coroutine
local contexts: { [thread]: context } = setmetatable({}, { __mode = "k" }) :: any

-- errors raised by luau inside this module carry this prefix, it gets replaced
-- with the chunk name and line of the lua code that was running
local internal_source = debug.info(1, "s")
local last_decorated: any = nil

-- decoding

local function new_instruction(o: number): instruction
	return {
		op = o,
		a = 0,
		b = 0,
		c = 0,
		is_kb = false,
		is_kc = false,
		kb = nil,
		kc = nil,
		k = nil,
		sbx = 0,
		proto = nil,
		capture_local = nil,
		capture_index = nil,
	}
end

local function decode(f: proto): { instruction }
	local code = f.code
	local constants = f.constants
	local size = #code
	local decoded: { instruction } = table_create(size) :: any

	local pc = 1
	while pc <= size do
		local raw = code[pc]
		local o = get_op(raw)
		local mode = modes[o]
		local inst = new_instruction(o)
		local a, b, c = get_a(raw), get_b(raw), get_c(raw)

		-- a is a register for everything except comparisons and jmp
		inst.a = if o == op.eq or o == op.lt or o == op.le or o == op.jmp then a else a + 1

		if mode.mode == opcodes.mode_abc then
			if mode.b == arg_k and b >= bit_rk then
				inst.is_kb = true
				inst.kb = constants[b - bit_rk + 1]
			elseif mode.b == arg_k or mode.b == arg_r then
				inst.b = b + 1
			else
				inst.b = b
			end
			if mode.c == arg_k and c >= bit_rk then
				inst.is_kc = true
				inst.kc = constants[c - bit_rk + 1]
			elseif mode.c == arg_k or mode.c == arg_r then
				inst.c = c + 1
			else
				inst.c = c
			end
		elseif mode.mode == opcodes.mode_abx then
			local bx = get_bx(raw)
			if mode.b == arg_k then
				inst.k = constants[bx + 1]
			end
			inst.b = bx
		else
			inst.sbx = get_sbx(raw)
		end

		decoded[pc] = inst

		-- per opcode adjustments
		if o == op.getupval or o == op.setupval then
			inst.b = b + 1 -- upvalues are 1 based too
		elseif o == op.loadbool then
			inst.k = b ~= 0
			inst.c = if c ~= 0 then 1 else 0
		elseif o == op.newtable then
			inst.b = fb_to_int(b)
			inst.c = fb_to_int(c)
		elseif o == op.setlist then
			local block = c
			inst.sbx = 0
			if c == 0 then
				block = code[pc + 1] or 1
				inst.sbx = 1
				pc += 1
				decoded[pc] = new_instruction(op.jmp) -- placeholder, never executed
			end
			inst.c = (block - 1) * fields_per_flush
		elseif o == op.closure then
			local child = f.protos[get_bx(raw) + 1]
			local count = child.num_upvals
			local capture_local: { boolean } = table_create(count) :: any
			local capture_index: { number } = table_create(count) :: any
			for n = 1, count do
				local pseudo = code[pc + n]
				capture_local[n] = get_op(pseudo) == op.move
				capture_index[n] = get_b(pseudo) + 1
			end
			inst.proto = child
			inst.capture_local = capture_local
			inst.capture_index = capture_index
		end

		pc += 1
	end

	f.decoded = decoded
	return decoded
end

-- upvalues

local function open_upvalue(list: { [number]: upvalue }, slot: number, memory: { any }): upvalue
	local uv = list[slot]
	if uv == nil then
		uv = { store = memory, index = slot, value = nil }
		list[slot] = uv
	end
	return uv
end

local function close_upvalues(list: { [number]: upvalue }, level: number)
	for slot, uv in list do
		if slot >= level then
			uv.value = uv.store[uv.index]
			uv.store = uv :: any -- the upvalue now stores its own value
			uv.index = "value"
			list[slot] = nil
		end
	end
end

-- limits

local function step(ctx: context, r: realm)
	local token = r.stop_token
	if token and token.stopped then
		error("vlua: script stopped", 0)
	end
	local steps = ctx.steps + 1
	ctx.steps = steps
	if steps > r.max_steps then
		error("vlua: step limit exceeded", 0)
	end
	if steps % 512 == 0 and os_clock() > ctx.deadline then
		error("vlua: timeout exceeded", 0)
	end
end

-- passes values through after restoring the depth (used after foreign calls)
local function restore(ctx: context, depth: number, ...: any): ...any
	ctx.depth = depth
	return ...
end

-- the interpreter

local execute: (cl: closure, ctx: context, ...any) -> ...any
local make_closure: (f: proto, upvals: { upvalue }, env: { [any]: any }, r: realm) -> (...any) -> ...any

-- calls any function from inside the vm, taking the fast path for vm closures
local function invoke(ctx: context, depth: number, fn: any, ...: any): ...any
	local callee = closure_records[fn]
	if callee then
		return execute(callee, ctx, ...)
	end
	return restore(ctx, depth, fn(...))
end

function execute(cl: closure, ctx: context, ...: any): ...any
	local f = cl.proto
	local insts = f.decoded or decode(f)
	local upvals = cl.upvals
	local env = cl.env
	local r = cl.realm
	local limited = r.limited

	-- push a frame
	local depth = ctx.depth + 1
	if depth > r.max_depth then
		error("stack overflow")
	end
	ctx.depth = depth

	-- frames (and their register tables) are reused per depth. a frame left
	-- behind by an error still owns open upvalues, they are closed here, which
	-- is exactly what lua does when it unwinds the stack
	local frame: frame = ctx.frames[depth]
	local memory: { any }
	if frame == nil then
		memory = table_create(f.max_stack) :: any
		local fresh: frame = { proto = f, closure = cl, pc = 0, memory = memory, open_upvals = nil }
		frame = fresh
		ctx.frames[depth] = fresh
	else
		local stale = frame.open_upvals
		if stale then
			close_upvalues(stale, 0)
			frame.open_upvals = nil
		end
		frame.proto = f
		frame.closure = cl
		memory = frame.memory
		table_clear(memory)
	end
	if limited then
		step(ctx, r)
	end

	-- arguments
	local num_params = f.num_params
	if num_params == 1 then
		memory[1] = (...)
	elseif num_params == 2 then
		memory[1], memory[2] = ...
	elseif num_params == 3 then
		memory[1], memory[2], memory[3] = ...
	elseif num_params > 3 then
		table_move({ ... }, 1, num_params, 1, memory)
	end

	local varargs: { any } = nil :: any
	local num_varargs = 0
	if f.is_vararg then
		varargs = { ... }
		num_varargs = math.max(select("#", ...) - num_params, 0)
	end

	local open_upvals: { [number]: upvalue }? = nil
	local top = 0 -- last slot in use after an open call / vararg
	local pc = 1

	while true do
		local inst = insts[pc]
		frame.pc = pc
		pc += 1
		local o = inst.op

		if o < 19 then
			if o < 9 then
				if o < 4 then
					if o < 2 then
						if o == 0 then
							-- move
							memory[inst.a] = memory[inst.b]
						else
							-- loadk
							memory[inst.a] = inst.k
						end
					elseif o == 2 then
						-- loadbool
						memory[inst.a] = inst.k
						pc += inst.c
					else
						-- loadnil
						for i = inst.a, inst.b do
							memory[i] = nil
						end
					end
				elseif o < 6 then
					if o == 4 then
						-- getupval
						local uv = upvals[inst.b]
						memory[inst.a] = uv.store[uv.index]
					else
						-- getglobal
						memory[inst.a] = env[inst.k]
					end
				elseif o == 6 then
					-- gettable
					memory[inst.a] = memory[inst.b][if inst.is_kc then inst.kc else memory[inst.c]]
				elseif o == 7 then
					-- setglobal
					env[inst.k] = memory[inst.a]
				else
					-- setupval
					local uv = upvals[inst.b]
					uv.store[uv.index] = memory[inst.a]
				end
			elseif o < 14 then
				if o < 11 then
					if o == 9 then
						-- settable
						memory[inst.a][if inst.is_kb then inst.kb else memory[inst.b]] =
							if inst.is_kc then inst.kc else memory[inst.c]
					else
						-- newtable
						memory[inst.a] = if inst.b > 0 then table_create(inst.b) else {}
					end
				elseif o == 11 then
					-- self
					local a = inst.a
					local object = memory[inst.b]
					memory[a + 1] = object
					memory[a] = object[if inst.is_kc then inst.kc else memory[inst.c]]
				elseif o == 12 then
					-- add
					memory[inst.a] = (if inst.is_kb then inst.kb else memory[inst.b])
						+ (if inst.is_kc then inst.kc else memory[inst.c])
				else
					-- sub
					memory[inst.a] = (if inst.is_kb then inst.kb else memory[inst.b])
						- (if inst.is_kc then inst.kc else memory[inst.c])
				end
			elseif o < 16 then
				if o == 14 then
					-- mul
					memory[inst.a] = (if inst.is_kb then inst.kb else memory[inst.b])
						* (if inst.is_kc then inst.kc else memory[inst.c])
				else
					-- div
					memory[inst.a] = (if inst.is_kb then inst.kb else memory[inst.b])
						/ (if inst.is_kc then inst.kc else memory[inst.c])
				end
			elseif o == 16 then
				-- mod
				memory[inst.a] = (if inst.is_kb then inst.kb else memory[inst.b])
					% (if inst.is_kc then inst.kc else memory[inst.c])
			elseif o == 17 then
				-- pow
				memory[inst.a] = (if inst.is_kb then inst.kb else memory[inst.b])
					^ (if inst.is_kc then inst.kc else memory[inst.c])
			else
				-- unm
				memory[inst.a] = -memory[inst.b]
			end
		elseif o < 28 then
			if o < 23 then
				if o < 21 then
					if o == 19 then
						-- not
						memory[inst.a] = not memory[inst.b]
					else
						-- len
						memory[inst.a] = #memory[inst.b]
					end
				elseif o == 21 then
					-- concat (right to left, like lua)
					local b = inst.b
					local c = inst.c
					if c - b == 1 then
						memory[inst.a] = memory[b] .. memory[c]
					else
						local s = memory[c]
						for i = c - 1, b, -1 do
							s = memory[i] .. s
						end
						memory[inst.a] = s
					end
				else
					-- jmp
					local sbx = inst.sbx
					pc += sbx
					if limited and sbx < 0 then
						step(ctx, r)
					end
				end
			elseif o < 25 then
				local lhs = if inst.is_kb then inst.kb else memory[inst.b]
				local rhs = if inst.is_kc then inst.kc else memory[inst.c]
				local passed = if o == 23 then lhs == rhs else lhs < rhs -- eq / lt
				if passed == (inst.a ~= 0) then
					local sbx = insts[pc].sbx
					pc += sbx
					if limited and sbx < 0 then
						step(ctx, r)
					end
				end
				pc += 1
			elseif o == 25 then
				-- le
				local lhs = if inst.is_kb then inst.kb else memory[inst.b]
				local rhs = if inst.is_kc then inst.kc else memory[inst.c]
				if (lhs <= rhs) == (inst.a ~= 0) then
					local sbx = insts[pc].sbx
					pc += sbx
					if limited and sbx < 0 then
						step(ctx, r)
					end
				end
				pc += 1
			elseif o == 26 then
				-- test
				if (not memory[inst.a]) ~= (inst.c ~= 0) then
					local sbx = insts[pc].sbx
					pc += sbx
					if limited and sbx < 0 then
						step(ctx, r)
					end
				end
				pc += 1
			else
				-- testset
				local value = memory[inst.b]
				if (not value) ~= (inst.c ~= 0) then
					memory[inst.a] = value
					local sbx = insts[pc].sbx
					pc += sbx
					if limited and sbx < 0 then
						step(ctx, r)
					end
				end
				pc += 1
			end
		elseif o < 33 then
			if o < 30 then
				if o == 28 then
					-- call
					local a = inst.a
					local b = inst.b
					local c = inst.c
					local fn = memory[a]
					local last = if b == 0 then top else a + b - 1
					local callee = closure_records[fn]
					if c == 2 then
						if callee then
							memory[a] = (execute(callee, ctx, unpack(memory, a + 1, last)))
						else
							memory[a] = (fn(unpack(memory, a + 1, last)))
							ctx.depth = depth
						end
					elseif c == 1 then
						if callee then
							execute(callee, ctx, unpack(memory, a + 1, last))
						else
							fn(unpack(memory, a + 1, last))
							ctx.depth = depth
						end
					else
						local results = table_pack(invoke(ctx, depth, fn, unpack(memory, a + 1, last)))
						local count = results.n
						if c == 0 then
							top = a + count - 1
						else
							count = c - 1
						end
						table_move(results, 1, count, a, memory)
					end
					env = cl.env -- the callee may have used setfenv
				else
					-- tailcall
					local a = inst.a
					local b = inst.b
					local fn = memory[a]
					local last = if b == 0 then top else a + b - 1
					if open_upvals then
						close_upvalues(open_upvals, 0)
						frame.open_upvals = nil
					end
					local callee = closure_records[fn]
					if callee then
						ctx.depth = depth - 1
						return execute(callee, ctx, unpack(memory, a + 1, last))
					end
					return restore(ctx, depth - 1, fn(unpack(memory, a + 1, last)))
				end
			elseif o == 30 then
				-- return
				local a = inst.a
				local b = inst.b
				if open_upvals then
					close_upvalues(open_upvals, 0)
					frame.open_upvals = nil
				end
				ctx.depth = depth - 1
				if b == 1 then
					return
				elseif b == 2 then
					return memory[a]
				elseif b == 0 then
					return unpack(memory, a, top)
				end
				return unpack(memory, a, a + b - 2)
			elseif o == 31 then
				-- forloop
				local a = inst.a
				local increment = memory[a + 2]
				local index = memory[a] + increment
				local limit = memory[a + 1]
				if if increment > 0 then index <= limit else limit <= index then
					memory[a] = index
					memory[a + 3] = index
					pc += inst.sbx
					if limited then
						step(ctx, r)
					end
				end
			else
				-- forprep
				local a = inst.a
				local init = tonumber(memory[a])
				local limit = tonumber(memory[a + 1])
				local increment = tonumber(memory[a + 2])
				if init == nil then
					error("'for' initial value must be a number")
				elseif limit == nil then
					error("'for' limit must be a number")
				elseif increment == nil then
					error("'for' step must be a number")
				end
				memory[a] = init - increment
				memory[a + 1] = limit
				memory[a + 2] = increment
				pc += inst.sbx
			end
		elseif o < 35 then
			if o == 33 then
				-- tforloop
				local a = inst.a
				local c = inst.c
				local base = a + 3
				local fn = memory[a]
				if c == 1 then
					memory[base] = (invoke(ctx, depth, fn, memory[a + 1], memory[a + 2]))
				elseif c == 2 then
					memory[base], memory[base + 1] = invoke(ctx, depth, fn, memory[a + 1], memory[a + 2])
				else
					local results = table_pack(invoke(ctx, depth, fn, memory[a + 1], memory[a + 2]))
					table_move(results, 1, c, base, memory)
				end
				env = cl.env -- the iterator may have used setfenv
				local control = memory[base]
				if control ~= nil then
					memory[a + 2] = control
					pc += insts[pc].sbx
					if limited then
						step(ctx, r)
					end
				end
				pc += 1
			else
				-- setlist
				local a = inst.a
				local count = inst.b
				if count == 0 then
					count = top - a
				end
				table_move(memory, a + 1, a + count, inst.c + 1, memory[a])
				pc += inst.sbx -- skip the extended count word, if any
			end
		elseif o == 35 then
			-- close
			if open_upvals then
				close_upvalues(open_upvals, inst.a)
			end
		elseif o == 36 then
			-- closure
			local capture_local = inst.capture_local :: { boolean }
			local capture_index = inst.capture_index :: { number }
			local count = #capture_index
			local captured: { upvalue } = table_create(count) :: any
			for i = 1, count do
				if capture_local[i] then
					if open_upvals == nil then
						local list: { [number]: upvalue } = {}
						open_upvals = list
						frame.open_upvals = list
					end
					captured[i] = open_upvalue(open_upvals :: any, capture_index[i], memory)
				else
					captured[i] = upvals[capture_index[i]]
				end
			end
			memory[inst.a] = make_closure(inst.proto :: proto, captured, env, r)
			pc += count
		else
			-- vararg
			local a = inst.a
			local b = inst.b
			if b == 0 then
				table_move(varargs, num_params + 1, num_params + num_varargs, a, memory)
				top = a + num_varargs - 1
			else
				for i = 1, b - 1 do
					memory[a + i - 1] = varargs[num_params + i]
				end
			end
		end
	end
end

-- errors

local function decorate(ctx: context, err: any): any
	if type(err) ~= "string" or err == last_decorated then
		return err
	end
	local rest = nil
	if string_find(err, internal_source, 1, true) == 1 then
		rest = string_match(err, "^:%d+: (.*)$", #internal_source + 1)
	end
	if rest == nil then
		return err -- not raised by the interpreter itself, leave it as is
	end
	local frame = ctx.frames[ctx.depth]
	local f = frame and frame.proto
	local message
	if f then
		local line = f.line_info[frame.pc] or 0
		message = string.format("%s:%d: %s", lexer.chunk_id(f.source), line, rest)
	else
		message = rest
	end
	last_decorated = message
	return message
end

local function finish(ctx: context, base: number, ok: boolean, ...: any): ...any
	if ok then
		ctx.depth = base
		return ...
	end
	local message = decorate(ctx, (...))
	ctx.depth = base
	error(message, 0)
end

-- closures

function make_closure(f: proto, upvals: { upvalue }, env: { [any]: any }, r: realm): (...any) -> ...any
	local record: closure = { proto = f, upvals = upvals, env = env, realm = r }

	local function entry(...: any): ...any
		local thread = coroutine_running()
		local ctx = contexts[thread]
		if ctx == nil then
			ctx = { frames = {}, depth = 0, steps = 0, deadline = math.huge }
			contexts[thread] = ctx
		end
		if closure_records[entry] == nil then
			closure_records[entry] = record -- lets later vm calls skip this wrapper
		end
		local base = ctx.depth
		if base == 0 then
			ctx.steps = 0
			ctx.deadline = if r.timeout then os_clock() + r.timeout else math.huge
		end
		return finish(ctx, base, pcall(execute, record, ctx, ...))
	end

	if r.fenv then
		closure_records[entry] = record -- getfenv / setfenv must find every closure
		wrappers[record] = entry
	end
	return entry
end

-- getfenv / setfenv
-- these only ever see vlua environments. levels walk the vlua call stack of the
-- calling coroutine, functions must be vlua closures, so loaded code can never
-- reach the environment of a real luau script or of the interpreter itself

local function current_context(name: string): context
	local ctx = contexts[coroutine_running()]
	if ctx == nil or ctx.depth == 0 then
		error(string.format("'%s' must be called from vlua code", name), 3)
	end
	return ctx
end

local function frame_at(ctx: context, level: number, name: string): closure
	if level ~= level or level < 1 or level % 1 ~= 0 then
		error(string.format("bad argument #1 to '%s' (invalid level)", name), 3)
	end
	local index = ctx.depth - level + 1
	local frame = if index >= 1 then ctx.frames[index] else nil
	if frame == nil or frame.closure == nil then
		error(string.format("bad argument #1 to '%s' (invalid level)", name), 3)
	end
	return frame.closure :: closure
end

-- resets the step / time budget of the running coroutine. meant to be called by
-- yielding helpers (a wrapped task.wait, for example), so a long lived loop that
-- yields regularly is never mistaken for a runaway one
local function reset_limits()
	local ctx = contexts[coroutine_running()]
	if ctx == nil or ctx.depth == 0 then
		return
	end
	local cl = ctx.frames[ctx.depth].closure
	local timeout = cl and cl.realm.timeout
	ctx.steps = 0
	ctx.deadline = if timeout then os_clock() + timeout else math.huge
end

local function caller_realm(ctx: context): realm
	return (ctx.frames[ctx.depth].closure :: closure).realm
end

local function vlua_getfenv(target: any): { [any]: any }
	local ctx = current_context("getfenv")
	if target == nil then
		target = 1
	end
	if type(target) == "number" then
		if target == 0 then
			return caller_realm(ctx).root_env
		end
		return frame_at(ctx, target, "getfenv").env
	elseif type(target) == "function" then
		local record = closure_records[target]
		if record then
			return record.env
		end
		return caller_realm(ctx).root_env -- luau functions report the global environment
	end
	error("bad argument #1 to 'getfenv' (number expected)", 2)
end

local function vlua_setfenv(target: any, env: any): any
	local ctx = current_context("setfenv")
	if type(env) ~= "table" then
		error("bad argument #2 to 'setfenv' (table expected)", 2)
	end
	local record: closure
	if type(target) == "number" then
		if target == 0 then
			error("'setfenv' cannot change the environment of a thread", 2)
		end
		record = frame_at(ctx, target, "setfenv")
	elseif type(target) == "function" and closure_records[target] then
		record = closure_records[target]
	else
		error("'setfenv' cannot change environment of given object", 2)
	end
	record.env = env
	return wrappers[record]
end

const fenv_library = table.freeze({
	getfenv = vlua_getfenv,
	setfenv = vlua_setfenv,
})

local function wrap(f: proto, env: { [any]: any }, r: realm): (...any) -> ...any
	return make_closure(f, {}, env, r)
end

local function is_closure(value: any): boolean
	if type(value) ~= "function" then
		return false
	elseif closure_records[value] then
		return true
	end
	local source, name = debug.info(value :: (...any) -> ...any, "sn")
	return source == internal_source and name == "entry"
end

return table.freeze({
	wrap = wrap,
	decode = decode,
	is_closure = is_closure,
	fenv_library = fenv_library,
	reset_limits = reset_limits,
})
