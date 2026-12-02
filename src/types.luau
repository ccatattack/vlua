--!strict
--[[
	vlua.types
	shared type definitions. every other module pulls its shapes from here.
]]

-- a value that can live in a constant table
export type constant = nil | boolean | number | string

-- a compiled lua 5.1 function prototype
export type proto = {
	source: string,
	line_defined: number,
	last_line_defined: number,
	num_upvals: number,
	num_params: number,
	is_vararg: boolean,
	max_stack: number,

	code: { number }, -- raw 32 bit lua 5.1 instructions
	line_info: { number },
	constants: { constant },
	num_constants: number, -- constants may contain nil, so the length is tracked
	protos: { proto },
	upvalue_names: { string },

	decoded: { instruction }?, -- lazily built by the vm
}

-- a pre decoded instruction, ready for the interpreter
export type instruction = {
	op: number,
	a: number,
	b: number,
	c: number,

	-- resolved rk operands
	is_kb: boolean,
	is_kc: boolean,
	kb: any,
	kc: any,

	k: any, -- constant for loadk / getglobal / setglobal
	sbx: number,

	-- closure only
	proto: proto?,
	capture_local: { boolean }?,
	capture_index: { number }?,
}

-- per load configuration
export type options = {
	chunk_name: string?, -- name shown in errors, defaults to [string "..."]
	env: { [any]: any }?, -- global table, defaults to a fresh sandbox
	globals: { [string]: any }?, -- extra globals merged into the default sandbox
	allow_bytecode: boolean?, -- accept precompiled bytecode (off by default)
	max_source_size: number?, -- bytes, defaults to 16 mb
	max_steps: number?, -- loop iterations + calls per entry, unlimited by default
	timeout: number?, -- seconds per entry, unlimited by default
	max_depth: number?, -- vm call depth per thread, defaults to 8000
	fenv: boolean?, -- expose vlua aware getfenv / setfenv to the loaded code
	stop_token: stop_token?, -- set .stopped = true to halt every closure of this load
}

-- shared flag used to stop a loaded chunk (and everything it created)
export type stop_token = { stopped: boolean }

-- shared state for every closure created from one load
export type realm = {
	chunk_name: string,
	limited: boolean,
	max_steps: number,
	timeout: number?,
	max_depth: number,
	fenv: boolean,
	root_env: { [any]: any }, -- the environment the chunk was loaded with
	stop_token: stop_token?,
}

-- per closure state
export type closure = {
	proto: proto,
	upvals: { upvalue },
	env: { [any]: any },
	realm: realm,
}

-- an upvalue points at a slot in a table (the stack while open, itself once closed)
export type upvalue = {
	store: { [any]: any },
	index: any,
	value: any,
}

-- one call frame (reused between calls)
export type frame = {
	proto: proto?,
	closure: closure?,
	pc: number,
	memory: { any }, -- register table, reused by every call at this depth
	open_upvals: { [number]: upvalue }?,
}

-- per thread execution context
export type context = {
	frames: { frame },
	depth: number,
	steps: number,
	deadline: number,
}

return nil
