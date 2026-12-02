--!strict
--!optimize 2
--[[
	vlua.opcodes
	lua 5.1 instruction set, layout and bit32 helpers.

	 31       23       14       6      0
	 +--------+--------+--------+------+
	 |   b    |   c    |   a    |  op  |   abc
	 +--------+--------+--------+------+
	 |       bx        |   a    |  op  |   abx / asbx
	 +-----------------+--------+------+
]]

local bit32_band = bit32.band
local bit32_bor = bit32.bor
local bit32_extract = bit32.extract
local bit32_replace = bit32.replace
local bit32_lshift = bit32.lshift

-- field sizes and positions
const size_op = 6
const size_a = 8
const size_b = 9
const size_c = 9
const size_bx = 18

const pos_a = 6
const pos_c = 14
const pos_b = 23
const pos_bx = 14

const max_arg_a = 255
const max_arg_b = 511
const max_arg_c = 511
const max_arg_bx = 262143
const max_arg_sbx = 131071

const bit_rk = 256 -- operands >= this are constant indices
const max_index_rk = 255
const no_reg = max_arg_a
const no_jump = -1
const fields_per_flush = 50
const multret = -1

-- opcode numbers, in lua 5.1 order
const op = table.freeze({
	move = 0,
	loadk = 1,
	loadbool = 2,
	loadnil = 3,
	getupval = 4,
	getglobal = 5,
	gettable = 6,
	setglobal = 7,
	setupval = 8,
	settable = 9,
	newtable = 10,
	self = 11,
	add = 12,
	sub = 13,
	mul = 14,
	div = 15,
	mod = 16,
	pow = 17,
	unm = 18,
	["not"] = 19,
	len = 20,
	concat = 21,
	jmp = 22,
	eq = 23,
	lt = 24,
	le = 25,
	test = 26,
	testset = 27,
	call = 28,
	tailcall = 29,
	["return"] = 30,
	forloop = 31,
	forprep = 32,
	tforloop = 33,
	setlist = 34,
	close = 35,
	closure = 36,
	vararg = 37,
})

const num_opcodes = 38

const names = table.freeze({
	[0] = "move", "loadk", "loadbool", "loadnil", "getupval", "getglobal", "gettable",
	"setglobal", "setupval", "settable", "newtable", "self", "add", "sub", "mul", "div",
	"mod", "pow", "unm", "not", "len", "concat", "jmp", "eq", "lt", "le", "test", "testset",
	"call", "tailcall", "return", "forloop", "forprep", "tforloop", "setlist", "close",
	"closure", "vararg",
})

-- instruction formats
const mode_abc = 0
const mode_abx = 1
const mode_asbx = 2

-- operand kinds
const arg_n = 0 -- unused
const arg_u = 1 -- used, raw
const arg_r = 2 -- register or jump offset
const arg_k = 3 -- constant or register

-- per opcode properties: { format, b kind, c kind, sets a, is test }
type op_info = { read mode: number, read b: number, read c: number, read sets_a: boolean, read is_test: boolean }

local function info(mode: number, b: number, c: number, sets_a: boolean, is_test: boolean): op_info
	return table.freeze({ mode = mode, b = b, c = c, sets_a = sets_a, is_test = is_test })
end

const modes: { [number]: op_info } = table.freeze({
	[0] = info(mode_abc, arg_r, arg_n, true, false), -- move
	info(mode_abx, arg_k, arg_n, true, false), -- loadk
	info(mode_abc, arg_u, arg_u, true, false), -- loadbool
	info(mode_abc, arg_r, arg_n, true, false), -- loadnil
	info(mode_abc, arg_u, arg_n, true, false), -- getupval
	info(mode_abx, arg_k, arg_n, true, false), -- getglobal
	info(mode_abc, arg_r, arg_k, true, false), -- gettable
	info(mode_abx, arg_k, arg_n, false, false), -- setglobal
	info(mode_abc, arg_u, arg_n, false, false), -- setupval
	info(mode_abc, arg_k, arg_k, false, false), -- settable
	info(mode_abc, arg_u, arg_u, true, false), -- newtable
	info(mode_abc, arg_r, arg_k, true, false), -- self
	info(mode_abc, arg_k, arg_k, true, false), -- add
	info(mode_abc, arg_k, arg_k, true, false), -- sub
	info(mode_abc, arg_k, arg_k, true, false), -- mul
	info(mode_abc, arg_k, arg_k, true, false), -- div
	info(mode_abc, arg_k, arg_k, true, false), -- mod
	info(mode_abc, arg_k, arg_k, true, false), -- pow
	info(mode_abc, arg_r, arg_n, true, false), -- unm
	info(mode_abc, arg_r, arg_n, true, false), -- not
	info(mode_abc, arg_r, arg_n, true, false), -- len
	info(mode_abc, arg_r, arg_r, true, false), -- concat
	info(mode_asbx, arg_r, arg_n, false, false), -- jmp
	info(mode_abc, arg_k, arg_k, false, true), -- eq
	info(mode_abc, arg_k, arg_k, false, true), -- lt
	info(mode_abc, arg_k, arg_k, false, true), -- le
	info(mode_abc, arg_r, arg_u, true, true), -- test
	info(mode_abc, arg_r, arg_u, true, true), -- testset
	info(mode_abc, arg_u, arg_u, true, false), -- call
	info(mode_abc, arg_u, arg_u, true, false), -- tailcall
	info(mode_abc, arg_u, arg_n, false, false), -- return
	info(mode_asbx, arg_r, arg_n, true, false), -- forloop
	info(mode_asbx, arg_r, arg_n, true, false), -- forprep
	info(mode_abc, arg_n, arg_u, false, true), -- tforloop
	info(mode_abc, arg_u, arg_u, false, false), -- setlist
	info(mode_abc, arg_n, arg_n, false, false), -- close
	info(mode_abx, arg_u, arg_n, true, false), -- closure
	info(mode_abc, arg_u, arg_n, true, false), -- vararg
})

-- decoding

local function get_op(i: number): number
	return bit32_band(i, 0x3f)
end

local function get_a(i: number): number
	return bit32_extract(i, pos_a, size_a)
end

local function get_b(i: number): number
	return bit32_extract(i, pos_b, size_b)
end

local function get_c(i: number): number
	return bit32_extract(i, pos_c, size_c)
end

local function get_bx(i: number): number
	return bit32_extract(i, pos_bx, size_bx)
end

local function get_sbx(i: number): number
	return bit32_extract(i, pos_bx, size_bx) - max_arg_sbx
end

-- patching

local function set_op(i: number, v: number): number
	return bit32_replace(i, v, 0, size_op)
end

local function set_a(i: number, v: number): number
	return bit32_replace(i, v, pos_a, size_a)
end

local function set_b(i: number, v: number): number
	return bit32_replace(i, v, pos_b, size_b)
end

local function set_c(i: number, v: number): number
	return bit32_replace(i, v, pos_c, size_c)
end

local function set_bx(i: number, v: number): number
	return bit32_replace(i, v, pos_bx, size_bx)
end

local function set_sbx(i: number, v: number): number
	return bit32_replace(i, v + max_arg_sbx, pos_bx, size_bx)
end

-- encoding

local function create_abc(o: number, a: number, b: number, c: number): number
	return bit32_bor(o, bit32_lshift(a, pos_a), bit32_lshift(c, pos_c), bit32_lshift(b, pos_b))
end

local function create_abx(o: number, a: number, bx: number): number
	return bit32_bor(o, bit32_lshift(a, pos_a), bit32_lshift(bx, pos_bx))
end

-- rk helpers

local function is_k(x: number): boolean
	return x >= bit_rk
end

local function rk_as_k(x: number): number
	return x + bit_rk
end

-- "floating point byte" used for newtable size hints

local function int_to_fb(x: number): number
	local e = 0
	while x >= 16 do
		x = bit32.rshift(x + 1, 1)
		e += 1
	end
	if x < 8 then
		return x
	end
	return bit32_bor(bit32_lshift(e + 1, 3), x - 8)
end

local function fb_to_int(x: number): number
	local e = bit32_extract(x, 3, 5)
	if e == 0 then
		return x
	end
	return bit32_lshift(bit32_band(x, 7) + 8, e - 1)
end

return table.freeze({
	op = op,
	names = names,
	modes = modes,
	num_opcodes = num_opcodes,

	mode_abc = mode_abc,
	mode_abx = mode_abx,
	mode_asbx = mode_asbx,
	arg_n = arg_n,
	arg_u = arg_u,
	arg_r = arg_r,
	arg_k = arg_k,

	max_arg_a = max_arg_a,
	max_arg_b = max_arg_b,
	max_arg_c = max_arg_c,
	max_arg_bx = max_arg_bx,
	max_arg_sbx = max_arg_sbx,
	bit_rk = bit_rk,
	max_index_rk = max_index_rk,
	no_reg = no_reg,
	no_jump = no_jump,
	fields_per_flush = fields_per_flush,
	multret = multret,

	get_op = get_op,
	get_a = get_a,
	get_b = get_b,
	get_c = get_c,
	get_bx = get_bx,
	get_sbx = get_sbx,
	set_op = set_op,
	set_a = set_a,
	set_b = set_b,
	set_c = set_c,
	set_bx = set_bx,
	set_sbx = set_sbx,
	create_abc = create_abc,
	create_abx = create_abx,
	is_k = is_k,
	rk_as_k = rk_as_k,
	int_to_fb = int_to_fb,
	fb_to_int = fb_to_int,
})
