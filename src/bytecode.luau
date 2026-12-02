--!strict
--!optimize 2
--[[
	vlua.bytecode
	reads and writes standard lua 5.1 binary chunks with the buffer library, and
	verifies prototypes before they are allowed anywhere near the vm.

	format: little endian, 4 byte int, 4 or 8 byte size_t, 4 byte instruction,
	8 byte double. this matches luac 5.1 on every common platform.
]]

const types = require(script.Parent.types)
const opcodes = require(script.Parent.opcodes)

type proto = types.proto

local buffer_create = buffer.create
local buffer_len = buffer.len
local buffer_copy = buffer.copy
local buffer_readu8 = buffer.readu8
local buffer_readu32 = buffer.readu32
local buffer_readf64 = buffer.readf64
local buffer_readstring = buffer.readstring
local buffer_writeu8 = buffer.writeu8
local buffer_writeu32 = buffer.writeu32
local buffer_writef64 = buffer.writef64
local buffer_writestring = buffer.writestring

local op = opcodes.op
local modes = opcodes.modes
local get_op = opcodes.get_op
local get_a = opcodes.get_a
local get_b = opcodes.get_b
local get_c = opcodes.get_c
local get_bx = opcodes.get_bx
local get_sbx = opcodes.get_sbx

const signature = "\27Lua"
const version = 0x51
const format = 0
const size_int = 4
const size_size_t = 8
const size_instruction = 4
const size_number = 8

const type_nil = 0
const type_boolean = 1
const type_number = 3
const type_string = 4

const max_proto_depth = 200

-- writer, a growable buffer

type writer = { data: buffer, size: number }

local function reserve(w: writer, extra: number)
	local needed = w.size + extra
	local capacity = buffer_len(w.data)
	if needed > capacity then
		local grown = buffer_create(math.max(needed, capacity * 2))
		buffer_copy(grown, 0, w.data, 0, w.size)
		w.data = grown
	end
end

local function write_u8(w: writer, v: number)
	reserve(w, 1)
	buffer_writeu8(w.data, w.size, v)
	w.size += 1
end

local function write_int(w: writer, v: number)
	reserve(w, 4)
	buffer_writeu32(w.data, w.size, v)
	w.size += 4
end

local function write_size(w: writer, v: number)
	reserve(w, 8)
	buffer_writeu32(w.data, w.size, v)
	buffer_writeu32(w.data, w.size + 4, 0)
	w.size += 8
end

local function write_number(w: writer, v: number)
	reserve(w, 8)
	buffer_writef64(w.data, w.size, v)
	w.size += 8
end

local function write_string(w: writer, s: string?)
	if s == nil then
		write_size(w, 0)
		return
	end
	local len = #s
	write_size(w, len + 1) -- includes the trailing \0
	reserve(w, len + 1)
	buffer_writestring(w.data, w.size, s)
	buffer_writeu8(w.data, w.size + len, 0)
	w.size += len + 1
end

local function dump_function(w: writer, f: proto, parent_source: string?)
	write_string(w, if f.source == parent_source then nil else f.source)
	write_int(w, f.line_defined)
	write_int(w, f.last_line_defined)
	write_u8(w, f.num_upvals)
	write_u8(w, f.num_params)
	write_u8(w, if f.is_vararg then 2 else 0)
	write_u8(w, f.max_stack)

	write_int(w, #f.code)
	for _, i in f.code do
		write_int(w, i)
	end

	write_int(w, f.num_constants)
	for i = 1, f.num_constants do
		local k = f.constants[i]
		local t = type(k)
		if t == "nil" then
			write_u8(w, type_nil)
		elseif t == "boolean" then
			write_u8(w, type_boolean)
			write_u8(w, if k then 1 else 0)
		elseif t == "number" then
			write_u8(w, type_number)
			write_number(w, k :: number)
		else
			write_u8(w, type_string)
			write_string(w, k :: string)
		end
	end

	write_int(w, #f.protos)
	for _, child in f.protos do
		dump_function(w, child, f.source)
	end

	write_int(w, #f.line_info)
	for _, line in f.line_info do
		write_int(w, line)
	end

	write_int(w, 0) -- local variables (stripped)
	write_int(w, #f.upvalue_names)
	for _, name in f.upvalue_names do
		write_string(w, name)
	end
end

local function dump(f: proto): buffer
	local w: writer = { data = buffer_create(256), size = 0 }
	reserve(w, 12)
	buffer_writestring(w.data, 0, signature)
	w.size = 4
	write_u8(w, version)
	write_u8(w, format)
	write_u8(w, 1) -- little endian
	write_u8(w, size_int)
	write_u8(w, size_size_t)
	write_u8(w, size_instruction)
	write_u8(w, size_number)
	write_u8(w, 0) -- floating point numbers
	dump_function(w, f, nil)

	local out = buffer_create(w.size)
	buffer_copy(out, 0, w.data, 0, w.size)
	return out
end

-- reader, every read is bounds checked so hostile input can only fail cleanly

type reader = { data: buffer, pos: number, len: number, size_t: number, depth: number }

local function malformed(why: string): never
	error("malformed bytecode: " .. why, 0)
end

local function need(r: reader, n: number)
	if n < 0 or r.pos + n > r.len then
		malformed("unexpected end of data")
	end
end

local function read_u8(r: reader): number
	need(r, 1)
	local v = buffer_readu8(r.data, r.pos)
	r.pos += 1
	return v
end

local function read_int(r: reader): number
	need(r, 4)
	local v = buffer_readu32(r.data, r.pos)
	r.pos += 4
	if v >= 0x80000000 then
		malformed("negative integer")
	end
	return v
end

local function read_size(r: reader): number
	local v
	if r.size_t == 4 then
		need(r, 4)
		v = buffer_readu32(r.data, r.pos)
		r.pos += 4
	else
		need(r, 8)
		v = buffer_readu32(r.data, r.pos)
		if buffer_readu32(r.data, r.pos + 4) ~= 0 then
			malformed("size out of range")
		end
		r.pos += 8
	end
	return v
end

-- a count of items that each take at least min_size bytes
local function read_count(r: reader, min_size: number): number
	local n = read_int(r)
	if n * min_size > r.len - r.pos then
		malformed("count exceeds data")
	end
	return n
end

local function read_string(r: reader): string?
	local len = read_size(r)
	if len == 0 then
		return nil
	end
	need(r, len)
	local s = buffer_readstring(r.data, r.pos, len - 1) -- drop the trailing \0
	r.pos += len
	return s
end

local function undump_function(r: reader, parent_source: string): proto
	r.depth += 1
	if r.depth > max_proto_depth then
		malformed("functions nested too deeply")
	end

	local source = read_string(r) or parent_source
	local f: proto = {
		source = source,
		line_defined = read_int(r),
		last_line_defined = read_int(r),
		num_upvals = read_u8(r),
		num_params = read_u8(r),
		is_vararg = read_u8(r) ~= 0,
		max_stack = read_u8(r),
		code = {},
		line_info = {},
		constants = {},
		num_constants = 0,
		protos = {},
		upvalue_names = {},
		decoded = nil,
	}

	local code_size = read_count(r, 4)
	local code: { number } = table.create(code_size) :: any
	for i = 1, code_size do
		code[i] = buffer_readu32(r.data, r.pos)
		r.pos += 4
	end
	f.code = code

	local num_constants = read_count(r, 1)
	local constants: { types.constant } = table.create(num_constants) :: any
	for i = 1, num_constants do
		local t = read_u8(r)
		if t == type_nil then
			constants[i] = nil
		elseif t == type_boolean then
			constants[i] = read_u8(r) ~= 0
		elseif t == type_number then
			need(r, 8)
			constants[i] = buffer_readf64(r.data, r.pos)
			r.pos += 8
		elseif t == type_string then
			constants[i] = read_string(r) or ""
		else
			malformed("unknown constant type")
		end
	end
	f.constants = constants
	f.num_constants = num_constants

	local num_protos = read_count(r, 12)
	for i = 1, num_protos do
		f.protos[i] = undump_function(r, source)
	end

	local num_lines = read_count(r, 4)
	local line_info: { number } = table.create(num_lines) :: any
	for i = 1, num_lines do
		line_info[i] = read_int(r)
	end
	f.line_info = line_info

	local num_locals = read_count(r, 8)
	for _ = 1, num_locals do
		read_string(r)
		read_int(r)
		read_int(r)
	end

	local num_upvalue_names = read_count(r, 4)
	for i = 1, num_upvalue_names do
		f.upvalue_names[i] = read_string(r) or ""
	end

	r.depth -= 1
	return f
end

local function undump(data: buffer): proto
	local r: reader = { data = data, pos = 0, len = buffer_len(data), size_t = 8, depth = 0 }
	need(r, 12)
	if buffer_readstring(data, 0, 4) ~= signature then
		malformed("bad signature")
	end
	r.pos = 4
	if read_u8(r) ~= version then
		malformed("version mismatch")
	end
	if read_u8(r) ~= format then
		malformed("format mismatch")
	end
	if read_u8(r) ~= 1 then
		malformed("big endian chunks are not supported")
	end
	if read_u8(r) ~= size_int then
		malformed("unsupported int size")
	end
	local size_t = read_u8(r)
	if size_t ~= 4 and size_t ~= 8 then
		malformed("unsupported size_t size")
	end
	r.size_t = size_t
	if read_u8(r) ~= size_instruction then
		malformed("unsupported instruction size")
	end
	if read_u8(r) ~= size_number then
		malformed("unsupported number size")
	end
	if read_u8(r) ~= 0 then
		malformed("integral numbers are not supported")
	end
	local f = undump_function(r, "=?")
	if r.pos ~= r.len then
		malformed("trailing data")
	end
	return f
end

-- verifier: a static check that every operand stays in range, so a crafted
-- chunk cannot make the vm read unrelated constants, upvalues or prototypes

local function invalid(f: proto, pc: number, why: string): never
	error(string.format("bad bytecode in %s at instruction %d: %s", f.source, pc, why), 0)
end

local function verify_function(f: proto)
	local code = f.code
	local size = #code
	local max_stack = f.max_stack
	local num_k = f.num_constants
	local num_upvals = f.num_upvals

	if size == 0 then
		invalid(f, 0, "empty function")
	end
	if f.num_params > max_stack then
		invalid(f, 0, "too many parameters")
	end
	if #f.line_info ~= 0 and #f.line_info ~= size then
		invalid(f, 0, "line info size mismatch")
	end
	if get_op(code[size]) ~= op["return"] then
		invalid(f, size, "missing final return")
	end

	local function check_reg(pc: number, r: number)
		if r >= max_stack then
			invalid(f, pc, "register out of range")
		end
	end

	local function check_rk(pc: number, x: number)
		if x >= opcodes.bit_rk then
			if x - opcodes.bit_rk >= num_k then
				invalid(f, pc, "constant out of range")
			end
		else
			check_reg(pc, x)
		end
	end

	local function check_jump(pc: number, target: number)
		if target < 1 or target > size then
			invalid(f, pc, "jump out of range")
		end
	end

	local pc = 1
	while pc <= size do
		local i = code[pc]
		local o = get_op(i)
		if o >= opcodes.num_opcodes then
			invalid(f, pc, "unknown opcode")
		end
		local mode = modes[o]
		local a = get_a(i)
		local b = get_b(i)
		local c = get_c(i)

		if o ~= op.jmp and o ~= op.eq and o ~= op.lt and o ~= op.le then
			check_reg(pc, a)
		end

		if mode.mode == opcodes.mode_abc then
			if mode.b == opcodes.arg_r then
				check_reg(pc, b)
			elseif mode.b == opcodes.arg_k then
				check_rk(pc, b)
			end
			if mode.c == opcodes.arg_r then
				check_reg(pc, c)
			elseif mode.c == opcodes.arg_k then
				check_rk(pc, c)
			end
		elseif mode.mode == opcodes.mode_abx then
			if mode.b == opcodes.arg_k then
				local bx = get_bx(i)
				if bx >= num_k then
					invalid(f, pc, "constant out of range")
				end
				if (o == op.getglobal or o == op.setglobal) and type(f.constants[bx + 1]) ~= "string" then
					invalid(f, pc, "global name must be a string")
				end
			end
		else -- asbx
			check_jump(pc, pc + 1 + get_sbx(i))
		end

		if mode.is_test then
			if pc + 1 > size or get_op(code[pc + 1]) ~= op.jmp then
				invalid(f, pc, "test must be followed by a jump")
			end
		end

		if o == op.loadbool and c ~= 0 then
			check_jump(pc, pc + 2)
		elseif o == op.loadnil then
			if b < a then
				invalid(f, pc, "bad nil range")
			end
		elseif o == op.getupval or o == op.setupval then
			if b >= num_upvals then
				invalid(f, pc, "upvalue out of range")
			end
		elseif o == op.concat then
			if c <= b then
				invalid(f, pc, "bad concat range")
			end
		elseif o == op.call or o == op.tailcall then
			if b > 0 then
				check_reg(pc, a + b - 1)
			end
			if c > 1 then
				check_reg(pc, a + c - 2)
			end
		elseif o == op["return"] or o == op.vararg then
			if b > 1 then
				check_reg(pc, a + b - 2)
			end
			if o == op.vararg and not f.is_vararg then
				invalid(f, pc, "vararg in a fixed argument function")
			end
		elseif o == op.forloop or o == op.forprep then
			check_reg(pc, a + 3)
		elseif o == op.tforloop then
			check_reg(pc, a + 2 + math.max(c, 1))
		elseif o == op.self then
			check_reg(pc, a + 1)
		elseif o == op.setlist then
			if b > 0 then
				check_reg(pc, a + b)
			end
			if c == 0 then
				pc += 1 -- the next word is a raw count, not an instruction
				if pc > size then
					invalid(f, pc, "missing setlist count")
				end
			end
		elseif o == op.closure then
			local bx = get_bx(i)
			local child = f.protos[bx + 1]
			if child == nil then
				invalid(f, pc, "prototype out of range")
			end
			for n = 1, child.num_upvals do
				local pseudo = code[pc + n]
				if pseudo == nil then
					invalid(f, pc, "missing upvalue capture")
				end
				local pseudo_op = get_op(pseudo)
				if pseudo_op == op.move then
					check_reg(pc + n, get_b(pseudo))
				elseif pseudo_op == op.getupval then
					if get_b(pseudo) >= num_upvals then
						invalid(f, pc + n, "upvalue out of range")
					end
				else
					invalid(f, pc + n, "bad upvalue capture")
				end
			end
			pc += child.num_upvals
		end
		pc += 1
	end

	for _, child in f.protos do
		verify_function(child)
	end
end

local function verify(f: proto)
	verify_function(f)
end

return table.freeze({
	dump = dump,
	undump = undump,
	verify = verify,
})
