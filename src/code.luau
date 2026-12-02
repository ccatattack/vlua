--!strict
--!optimize 2
--[[
	vlua.code
	lua 5.1 code generator (a port of lcode.c). instructions are raw 32 bit
	numbers patched in place with bit32.
]]

const types = require(script.Parent.types)
const opcodes = require(script.Parent.opcodes)
const lexer = require(script.Parent.lexer)

type proto = types.proto

local op = opcodes.op
local create_abc = opcodes.create_abc
local create_abx = opcodes.create_abx
local get_op = opcodes.get_op
local get_a = opcodes.get_a
local get_b = opcodes.get_b
local get_c = opcodes.get_c
local get_sbx = opcodes.get_sbx
local set_a = opcodes.set_a
local set_b = opcodes.set_b
local set_c = opcodes.set_c
local set_sbx = opcodes.set_sbx
local is_k = opcodes.is_k
local rk_as_k = opcodes.rk_as_k
local modes = opcodes.modes

const no_jump = opcodes.no_jump
const no_reg = opcodes.no_reg
const max_arg_sbx = opcodes.max_arg_sbx
const max_arg_c = opcodes.max_arg_c
const max_index_rk = opcodes.max_index_rk
const fields_per_flush = opcodes.fields_per_flush
const multret = opcodes.multret
const max_stack = 250

-- expression kinds

const kind = table.freeze({
	void = 0, -- no value
	["nil"] = 1,
	["true"] = 2,
	["false"] = 3,
	k = 4, -- info = constant index
	knum = 5, -- nval = numerical value
	["local"] = 6, -- info = local register
	upval = 7, -- info = upvalue index
	global = 8, -- info = constant index of the name
	indexed = 9, -- info = table register, aux = key rk
	jmp = 10, -- info = instruction pc
	relocable = 11, -- info = instruction pc
	nonreloc = 12, -- info = result register
	call = 13, -- info = instruction pc
	vararg = 14, -- info = instruction pc
})

const k_nil = kind["nil"]
const k_true = kind["true"]
const k_false = kind["false"]
const k_k = kind.k
const k_knum = kind.knum
const k_local = kind["local"]
const k_upval = kind.upval
const k_global = kind.global
const k_indexed = kind.indexed
const k_jmp = kind.jmp
const k_relocable = kind.relocable
const k_nonreloc = kind.nonreloc
const k_call = kind.call
const k_vararg = kind.vararg

export type expdesc = {
	kind: number,
	info: number,
	aux: number,
	nval: number,
	t: number, -- patch list of exit when true
	f: number, -- patch list of exit when false
}

export type block = {
	previous: block?,
	break_list: number,
	nactvar: number,
	upval: boolean,
	is_breakable: boolean,
}

export type func_state = {
	proto: proto,
	prev: func_state?,
	ls: lexer.lex_state,
	bl: block?,
	pc: number,
	last_target: number,
	jpc: number,
	free_reg: number,
	nactvar: number,
	actvar: { string },
	upvalues: { { kind: number, info: number } },
	constant_cache: { [any]: number },
}

-- binary / unary operators (order matters, see parser priorities)

const opr = table.freeze({
	add = 0,
	sub = 1,
	mul = 2,
	div = 3,
	mod = 4,
	pow = 5,
	concat = 6,
	ne = 7,
	eq = 8,
	lt = 9,
	le = 10,
	gt = 11,
	ge = 12,
	["and"] = 13,
	["or"] = 14,
	none = 15,

	minus = 16,
	["not"] = 17,
	len = 18,
	no_unary = 19,
})

local arith_ops: { [number]: number } = table.freeze({
	[opr.add] = op.add,
	[opr.sub] = op.sub,
	[opr.mul] = op.mul,
	[opr.div] = op.div,
	[opr.mod] = op.mod,
	[opr.pow] = op.pow,
})

-- expression helpers

local function new_exp(k: number, info: number): expdesc
	return { kind = k, info = info, aux = 0, nval = 0, t = no_jump, f = no_jump }
end

local function init_exp(e: expdesc, k: number, info: number)
	e.kind = k
	e.info = info
	e.t = no_jump
	e.f = no_jump
end

local function copy_exp(into: expdesc, from: expdesc)
	into.kind = from.kind
	into.info = from.info
	into.aux = from.aux
	into.nval = from.nval
	into.t = from.t
	into.f = from.f
end

local function has_jumps(e: expdesc): boolean
	return e.t ~= e.f
end

local function is_numeral(e: expdesc): boolean
	return e.kind == k_knum and e.t == no_jump and e.f == no_jump
end

local function has_multret(k: number): boolean
	return k == k_call or k == k_vararg
end

local function get_code(fs: func_state, e: expdesc): number
	return fs.proto.code[e.info + 1]
end

local function set_code(fs: func_state, e: expdesc, i: number)
	fs.proto.code[e.info + 1] = i
end

-- emitting

local fix_jump, patch_list_aux

local function discharge_jpc(fs: func_state)
	patch_list_aux(fs, fs.jpc, fs.pc, no_reg, fs.pc)
	fs.jpc = no_jump
end

local function emit(fs: func_state, i: number, line: number): number
	discharge_jpc(fs) -- pc will change
	local pc = fs.pc
	fs.proto.code[pc + 1] = i
	fs.proto.line_info[pc + 1] = line
	fs.pc = pc + 1
	return pc
end

local function code_abc(fs: func_state, o: number, a: number, b: number, c: number): number
	return emit(fs, create_abc(o, a, b, c), fs.ls.last_line)
end

local function code_abx(fs: func_state, o: number, a: number, bx: number): number
	return emit(fs, create_abx(o, a, bx), fs.ls.last_line)
end

local function code_asbx(fs: func_state, o: number, a: number, sbx: number): number
	return code_abx(fs, o, a, sbx + max_arg_sbx)
end

local function fix_line(fs: func_state, line: number)
	fs.proto.line_info[fs.pc] = line
end

-- jump lists

local function get_jump(fs: func_state, pc: number): number
	local offset = get_sbx(fs.proto.code[pc + 1])
	if offset == no_jump then
		return no_jump -- end of list
	end
	return pc + 1 + offset
end

-- returns the pc of the instruction controlling a jump (its test, if any)
local function get_jump_control(fs: func_state, pc: number): number
	if pc >= 1 and modes[get_op(fs.proto.code[pc])].is_test then
		return pc - 1
	end
	return pc
end

function fix_jump(fs: func_state, pc: number, dest: number)
	local offset = dest - (pc + 1)
	if math.abs(offset) > max_arg_sbx then
		lexer.syntax_error(fs.ls, "control structure too long")
	end
	local code = fs.proto.code
	code[pc + 1] = set_sbx(code[pc + 1], offset)
end

local function concat(fs: func_state, l1: number, l2: number): number
	if l2 == no_jump then
		return l1
	elseif l1 == no_jump then
		return l2
	end
	local list = l1
	local next_jump = get_jump(fs, list)
	while next_jump ~= no_jump do
		list = next_jump
		next_jump = get_jump(fs, list)
	end
	fix_jump(fs, list, l2)
	return l1
end

local function get_label(fs: func_state): number
	fs.last_target = fs.pc
	return fs.pc
end

local function jump(fs: func_state): number
	local jpc = fs.jpc -- save list of jumps to here
	fs.jpc = no_jump
	local j = code_asbx(fs, op.jmp, 0, no_jump)
	return concat(fs, j, jpc)
end

local function ret(fs: func_state, first: number, count: number)
	code_abc(fs, op["return"], first, count + 1, 0)
end

local function cond_jump(fs: func_state, o: number, a: number, b: number, c: number): number
	code_abc(fs, o, a, b, c)
	return jump(fs)
end

local function need_value(fs: func_state, list: number): boolean
	while list ~= no_jump do
		local i = fs.proto.code[get_jump_control(fs, list) + 1]
		if get_op(i) ~= op.testset then
			return true
		end
		list = get_jump(fs, list)
	end
	return false
end

local function patch_test_reg(fs: func_state, node: number, reg: number): boolean
	local code = fs.proto.code
	local index = get_jump_control(fs, node) + 1
	local i = code[index]
	if get_op(i) ~= op.testset then
		return false -- cannot patch other instructions
	end
	if reg ~= no_reg and reg ~= get_b(i) then
		code[index] = set_a(i, reg)
	else -- no register to put the value or register already has it
		code[index] = create_abc(op.test, get_b(i), 0, get_c(i))
	end
	return true
end

local function remove_values(fs: func_state, list: number)
	while list ~= no_jump do
		patch_test_reg(fs, list, no_reg)
		list = get_jump(fs, list)
	end
end

function patch_list_aux(fs: func_state, list: number, value_target: number, reg: number, default_target: number)
	while list ~= no_jump do
		local next_jump = get_jump(fs, list)
		if patch_test_reg(fs, list, reg) then
			fix_jump(fs, list, value_target)
		else
			fix_jump(fs, list, default_target)
		end
		list = next_jump
	end
end

local function patch_to_here(fs: func_state, list: number)
	get_label(fs)
	fs.jpc = concat(fs, fs.jpc, list)
end

local function patch_list(fs: func_state, list: number, target: number)
	if target == fs.pc then
		patch_to_here(fs, list)
	else
		patch_list_aux(fs, list, target, no_reg, target)
	end
end

-- registers

local function check_stack(fs: func_state, n: number)
	local new_stack = fs.free_reg + n
	if new_stack > fs.proto.max_stack then
		if new_stack >= max_stack then
			lexer.syntax_error(fs.ls, "function or expression too complex")
		end
		fs.proto.max_stack = new_stack
	end
end

local function reserve_regs(fs: func_state, n: number)
	check_stack(fs, n)
	fs.free_reg += n
end

local function free_reg(fs: func_state, reg: number)
	if not is_k(reg) and reg >= fs.nactvar then
		fs.free_reg -= 1
	end
end

local function free_exp(fs: func_state, e: expdesc)
	if e.kind == k_nonreloc then
		free_reg(fs, e.info)
	end
end

-- constants

const nil_key = table.freeze({})

local function add_constant(fs: func_state, key: any, value: any): number
	local cache = fs.constant_cache
	local index = cache[key]
	if index then
		return index
	end
	local f = fs.proto
	index = f.num_constants
	f.constants[index + 1] = value
	f.num_constants = index + 1
	cache[key] = index
	return index
end

local function string_k(fs: func_state, s: string): number
	return add_constant(fs, s, s)
end

local function number_k(fs: func_state, n: number): number
	return add_constant(fs, n, n)
end

local function bool_k(fs: func_state, b: boolean): number
	return add_constant(fs, b, b)
end

local function nil_k(fs: func_state): number
	return add_constant(fs, nil_key, nil)
end

-- multiple results

local function set_returns(fs: func_state, e: expdesc, count: number)
	if e.kind == k_call then
		set_code(fs, e, set_c(get_code(fs, e), count + 1))
	elseif e.kind == k_vararg then
		local i = get_code(fs, e)
		i = set_b(i, count + 1)
		i = set_a(i, fs.free_reg)
		set_code(fs, e, i)
		reserve_regs(fs, 1)
	end
end

local function set_multret(fs: func_state, e: expdesc)
	set_returns(fs, e, multret)
end

local function set_one_ret(fs: func_state, e: expdesc)
	if e.kind == k_call then
		e.kind = k_nonreloc
		e.info = get_a(get_code(fs, e))
	elseif e.kind == k_vararg then
		set_code(fs, e, set_b(get_code(fs, e), 2))
		e.kind = k_relocable
	end
end

-- discharging

local function code_nil(fs: func_state, from: number, n: number)
	if fs.pc > fs.last_target then -- no jumps to current position?
		if fs.pc == 0 then
			if from >= fs.nactvar then
				return -- positions are already clean
			end
		else
			local code = fs.proto.code
			local previous = code[fs.pc]
			if get_op(previous) == op.loadnil then
				local p_from = get_a(previous)
				local p_to = get_b(previous)
				if p_from <= from and from <= p_to + 1 then -- can connect both?
					if from + n - 1 > p_to then
						code[fs.pc] = set_b(previous, from + n - 1)
					end
					return
				end
			end
		end
	end
	code_abc(fs, op.loadnil, from, from + n - 1, 0)
end

local function discharge_vars(fs: func_state, e: expdesc)
	local k = e.kind
	if k == k_local then
		e.kind = k_nonreloc
	elseif k == k_upval then
		e.info = code_abc(fs, op.getupval, 0, e.info, 0)
		e.kind = k_relocable
	elseif k == k_global then
		e.info = code_abx(fs, op.getglobal, 0, e.info)
		e.kind = k_relocable
	elseif k == k_indexed then
		free_reg(fs, e.aux)
		free_reg(fs, e.info)
		e.info = code_abc(fs, op.gettable, 0, e.info, e.aux)
		e.kind = k_relocable
	elseif k == k_vararg or k == k_call then
		set_one_ret(fs, e)
	end
end

local function code_label(fs: func_state, a: number, b: number, jump_over: number): number
	get_label(fs) -- these instructions may be jump targets
	return code_abc(fs, op.loadbool, a, b, jump_over)
end

local function discharge_to_reg(fs: func_state, e: expdesc, reg: number)
	discharge_vars(fs, e)
	local k = e.kind
	if k == k_nil then
		code_nil(fs, reg, 1)
	elseif k == k_false or k == k_true then
		code_abc(fs, op.loadbool, reg, if k == k_true then 1 else 0, 0)
	elseif k == k_k then
		code_abx(fs, op.loadk, reg, e.info)
	elseif k == k_knum then
		code_abx(fs, op.loadk, reg, number_k(fs, e.nval))
	elseif k == k_relocable then
		set_code(fs, e, set_a(get_code(fs, e), reg))
	elseif k == k_nonreloc then
		if reg ~= e.info then
			code_abc(fs, op.move, reg, e.info, 0)
		end
	else
		return -- void or jmp, nothing to do
	end
	e.info = reg
	e.kind = k_nonreloc
end

local function discharge_to_any_reg(fs: func_state, e: expdesc)
	if e.kind ~= k_nonreloc then
		reserve_regs(fs, 1)
		discharge_to_reg(fs, e, fs.free_reg - 1)
	end
end

local function exp_to_reg(fs: func_state, e: expdesc, reg: number)
	discharge_to_reg(fs, e, reg)
	if e.kind == k_jmp then
		e.t = concat(fs, e.t, e.info) -- this jump
	end
	if has_jumps(e) then
		local load_false = no_jump -- position of an eventual load false
		local load_true = no_jump -- position of an eventual load true
		if need_value(fs, e.t) or need_value(fs, e.f) then
			local fj = if e.kind == k_jmp then no_jump else jump(fs)
			load_false = code_label(fs, reg, 0, 1)
			load_true = code_label(fs, reg, 1, 0)
			patch_to_here(fs, fj)
		end
		local final = get_label(fs) -- position after the whole expression
		patch_list_aux(fs, e.f, final, reg, load_false)
		patch_list_aux(fs, e.t, final, reg, load_true)
	end
	e.f = no_jump
	e.t = no_jump
	e.info = reg
	e.kind = k_nonreloc
end

local function exp_to_next_reg(fs: func_state, e: expdesc)
	discharge_vars(fs, e)
	free_exp(fs, e)
	reserve_regs(fs, 1)
	exp_to_reg(fs, e, fs.free_reg - 1)
end

local function exp_to_any_reg(fs: func_state, e: expdesc): number
	discharge_vars(fs, e)
	if e.kind == k_nonreloc then
		if not has_jumps(e) then
			return e.info -- already in a register
		end
		if e.info >= fs.nactvar then -- register is not a local?
			exp_to_reg(fs, e, e.info)
			return e.info
		end
	end
	exp_to_next_reg(fs, e)
	return e.info
end

local function exp_to_val(fs: func_state, e: expdesc)
	if has_jumps(e) then
		exp_to_any_reg(fs, e)
	else
		discharge_vars(fs, e)
	end
end

local function exp_to_rk(fs: func_state, e: expdesc): number
	exp_to_val(fs, e)
	local k = e.kind
	if k == k_knum or k == k_true or k == k_false or k == k_nil then
		if fs.proto.num_constants <= max_index_rk then -- constant fits in an rk operand?
			e.info = if k == k_nil
				then nil_k(fs)
				elseif k == k_knum then number_k(fs, e.nval)
				else bool_k(fs, k == k_true)
			e.kind = k_k
			return rk_as_k(e.info)
		end
	elseif k == k_k then
		if e.info <= max_index_rk then
			return rk_as_k(e.info)
		end
	end
	return exp_to_any_reg(fs, e) -- not a constant in range, use a register
end

local function store_var(fs: func_state, var: expdesc, ex: expdesc)
	local k = var.kind
	if k == k_local then
		free_exp(fs, ex)
		exp_to_reg(fs, ex, var.info)
		return
	elseif k == k_upval then
		local e = exp_to_any_reg(fs, ex)
		code_abc(fs, op.setupval, e, var.info, 0)
	elseif k == k_global then
		local e = exp_to_any_reg(fs, ex)
		code_abx(fs, op.setglobal, e, var.info)
	elseif k == k_indexed then
		local e = exp_to_rk(fs, ex)
		code_abc(fs, op.settable, var.info, var.aux, e)
	end
	free_exp(fs, ex)
end

local function code_self(fs: func_state, e: expdesc, key: expdesc)
	exp_to_any_reg(fs, e)
	free_exp(fs, e)
	local func = fs.free_reg
	reserve_regs(fs, 2)
	code_abc(fs, op.self, func, e.info, exp_to_rk(fs, key))
	free_exp(fs, key)
	e.info = func
	e.kind = k_nonreloc
end

-- conditionals

local function invert_jump(fs: func_state, e: expdesc)
	local code = fs.proto.code
	local index = get_jump_control(fs, e.info) + 1
	local i = code[index]
	code[index] = set_a(i, if get_a(i) == 0 then 1 else 0)
end

local function jump_on_cond(fs: func_state, e: expdesc, cond: number): number
	if e.kind == k_relocable then
		local ie = get_code(fs, e)
		if get_op(ie) == op["not"] then
			fs.pc -= 1 -- remove the previous not
			table.remove(fs.proto.code)
			table.remove(fs.proto.line_info)
			return cond_jump(fs, op.test, get_b(ie), 0, 1 - cond)
		end
	end
	discharge_to_any_reg(fs, e)
	free_exp(fs, e)
	return cond_jump(fs, op.testset, no_reg, e.info, cond)
end

local function go_if_true(fs: func_state, e: expdesc)
	discharge_vars(fs, e)
	local k = e.kind
	local pc
	if k == k_k or k == k_knum or k == k_true then
		pc = no_jump -- always true, do nothing
	elseif k == k_jmp then
		invert_jump(fs, e)
		pc = e.info
	else
		pc = jump_on_cond(fs, e, 0)
	end
	e.f = concat(fs, e.f, pc) -- insert last jump in the false list
	patch_to_here(fs, e.t)
	e.t = no_jump
end

local function go_if_false(fs: func_state, e: expdesc)
	discharge_vars(fs, e)
	local k = e.kind
	local pc
	if k == k_nil or k == k_false then
		pc = no_jump -- always false, do nothing
	elseif k == k_jmp then
		pc = e.info
	else
		pc = jump_on_cond(fs, e, 1)
	end
	e.t = concat(fs, e.t, pc) -- insert last jump in the true list
	patch_to_here(fs, e.f)
	e.f = no_jump
end

local function code_not(fs: func_state, e: expdesc)
	discharge_vars(fs, e)
	local k = e.kind
	if k == k_nil or k == k_false then
		e.kind = k_true
	elseif k == k_k or k == k_knum or k == k_true then
		e.kind = k_false
	elseif k == k_jmp then
		invert_jump(fs, e)
	elseif k == k_relocable or k == k_nonreloc then
		discharge_to_any_reg(fs, e)
		free_exp(fs, e)
		e.info = code_abc(fs, op["not"], 0, e.info, 0)
		e.kind = k_relocable
	end
	-- swap true and false lists
	e.f, e.t = e.t, e.f
	remove_values(fs, e.f)
	remove_values(fs, e.t)
end

local function indexed(fs: func_state, t: expdesc, key: expdesc)
	t.aux = exp_to_rk(fs, key)
	t.kind = k_indexed
end

-- arithmetic

local function fold_constants(o: number, e1: expdesc, e2: expdesc): boolean
	if not is_numeral(e1) or not is_numeral(e2) then
		return false
	end
	local v1, v2 = e1.nval, e2.nval
	local r
	if o == op.add then
		r = v1 + v2
	elseif o == op.sub then
		r = v1 - v2
	elseif o == op.mul then
		r = v1 * v2
	elseif o == op.div then
		if v2 == 0 then
			return false -- do not attempt to divide by 0
		end
		r = v1 / v2
	elseif o == op.mod then
		if v2 == 0 then
			return false
		end
		r = v1 % v2
	elseif o == op.pow then
		r = v1 ^ v2
	elseif o == op.unm then
		r = -v1
	else
		return false -- no folding for len
	end
	if r ~= r then
		return false -- do not produce nan
	end
	e1.nval = r
	return true
end

local function code_arith(fs: func_state, o: number, e1: expdesc, e2: expdesc)
	if fold_constants(o, e1, e2) then
		return
	end
	local o2 = if o ~= op.unm and o ~= op.len then exp_to_rk(fs, e2) else 0
	local o1 = exp_to_rk(fs, e1)
	if o1 > o2 then
		free_exp(fs, e1)
		free_exp(fs, e2)
	else
		free_exp(fs, e2)
		free_exp(fs, e1)
	end
	e1.info = code_abc(fs, o, 0, o1, o2)
	e1.kind = k_relocable
end

local function code_compare(fs: func_state, o: number, cond: number, e1: expdesc, e2: expdesc)
	local o1 = exp_to_rk(fs, e1)
	local o2 = exp_to_rk(fs, e2)
	free_exp(fs, e2)
	free_exp(fs, e1)
	if cond == 0 and o ~= op.eq then
		o1, o2 = o2, o1 -- exchange args to replace by < or <=
		cond = 1
	end
	e1.info = cond_jump(fs, o, cond, o1, o2)
	e1.kind = k_jmp
end

local function prefix(fs: func_state, o: number, e: expdesc)
	local e2 = new_exp(k_knum, 0)
	if o == opr.minus then
		if not is_numeral(e) then
			exp_to_any_reg(fs, e) -- cannot operate on non numeric constants
		end
		code_arith(fs, op.unm, e, e2)
	elseif o == opr["not"] then
		code_not(fs, e)
	elseif o == opr.len then
		exp_to_any_reg(fs, e) -- cannot operate on constants
		code_arith(fs, op.len, e, e2)
	end
end

local function infix(fs: func_state, o: number, v: expdesc)
	if o == opr["and"] then
		go_if_true(fs, v)
	elseif o == opr["or"] then
		go_if_false(fs, v)
	elseif o == opr.concat then
		exp_to_next_reg(fs, v) -- operand must be on the stack
	elseif arith_ops[o] then
		if not is_numeral(v) then
			exp_to_rk(fs, v)
		end
	else
		exp_to_rk(fs, v)
	end
end

local function postfix(fs: func_state, o: number, e1: expdesc, e2: expdesc)
	if o == opr["and"] then
		discharge_vars(fs, e2)
		e2.f = concat(fs, e2.f, e1.f)
		copy_exp(e1, e2)
	elseif o == opr["or"] then
		discharge_vars(fs, e2)
		e2.t = concat(fs, e2.t, e1.t)
		copy_exp(e1, e2)
	elseif o == opr.concat then
		exp_to_val(fs, e2)
		if e2.kind == k_relocable and get_op(get_code(fs, e2)) == op.concat then
			free_exp(fs, e1)
			set_code(fs, e2, set_b(get_code(fs, e2), e1.info))
			e1.kind = k_relocable
			e1.info = e2.info
		else
			exp_to_next_reg(fs, e2) -- operand must be on the stack
			code_arith(fs, op.concat, e1, e2)
		end
	elseif arith_ops[o] then
		code_arith(fs, arith_ops[o], e1, e2)
	elseif o == opr.eq then
		code_compare(fs, op.eq, 1, e1, e2)
	elseif o == opr.ne then
		code_compare(fs, op.eq, 0, e1, e2)
	elseif o == opr.lt then
		code_compare(fs, op.lt, 1, e1, e2)
	elseif o == opr.le then
		code_compare(fs, op.le, 1, e1, e2)
	elseif o == opr.gt then
		code_compare(fs, op.lt, 0, e1, e2)
	elseif o == opr.ge then
		code_compare(fs, op.le, 0, e1, e2)
	end
end

local function set_list(fs: func_state, base: number, num_elements: number, to_store: number)
	local c = (num_elements - 1) // fields_per_flush + 1
	local b = if to_store == multret then 0 else to_store
	if c <= max_arg_c then
		code_abc(fs, op.setlist, base, b, c)
	else
		code_abc(fs, op.setlist, base, b, 0)
		emit(fs, c, fs.ls.last_line) -- raw count stored as the next "instruction"
	end
	fs.free_reg = base + 1 -- free registers holding list values
end

return table.freeze({
	kind = kind,
	opr = opr,
	no_jump = no_jump,
	multret = multret,

	new_exp = new_exp,
	init_exp = init_exp,
	has_multret = has_multret,
	get_code = get_code,
	set_code = set_code,

	code_abc = code_abc,
	code_abx = code_abx,
	code_asbx = code_asbx,
	fix_line = fix_line,
	jump = jump,
	ret = ret,
	concat = concat,
	get_label = get_label,
	patch_list = patch_list,
	patch_to_here = patch_to_here,

	check_stack = check_stack,
	reserve_regs = reserve_regs,
	string_k = string_k,
	number_k = number_k,

	code_nil = code_nil,
	set_returns = set_returns,
	set_multret = set_multret,
	set_one_ret = set_one_ret,
	discharge_vars = discharge_vars,
	exp_to_next_reg = exp_to_next_reg,
	exp_to_any_reg = exp_to_any_reg,
	exp_to_val = exp_to_val,
	exp_to_rk = exp_to_rk,
	store_var = store_var,
	code_self = code_self,
	go_if_true = go_if_true,
	indexed = indexed,
	prefix = prefix,
	infix = infix,
	postfix = postfix,
	set_list = set_list,
})
