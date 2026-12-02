--!strict
--!optimize 2
--[[
	vlua 2
	a lua 5.1 compiler and virtual machine written in luau. runs anywhere,
	regardless of LoadStringEnabled.

	usage
		local vlua = require(path.to.vlua)

		local fn, err = vlua.load("print('hello from vlua')")
		fn()

		-- with options
		local fn, err = vlua.load(source, {
			chunk_name = "user_script",
			env = vlua.create_env({ require = require }),
			max_steps = 1_000_000,
			timeout = 0.5,
			fenv = true, -- vlua aware getfenv / setfenv
		})

		-- precompile once, load many times (bytecode is a buffer)
		local bytecode = vlua.compile(source)
		local fn = vlua.load(bytecode, { allow_bytecode = true })

		-- old vlua call style still works
		local fn, err = vlua(source, env)

	modules
		types     shared type definitions
		opcodes   instruction layout and bit32 helpers
		lexer     buffer based tokenizer
		code      code generator
		parser    parser, produces prototypes directly
		bytecode  lua 5.1 binary chunk reader / writer / verifier
		vm        interpreter
		sandbox   default global environments

	compiling is pure (no shared mutable state), so vlua.compile is safe to call
	from a desynchronized actor, and the resulting buffer can be sent across
	actors and loaded on the other side.

	credits: based on the design of yueliang (kein-hong man) and fione (rerumu),
	both following the reference lua 5.1 implementation.
]]

const types = require(script.types)
const lexer = require(script.lexer)
const parser = require(script.parser)
const bytecode = require(script.bytecode)
const vm = require(script.vm)
const sandbox = require(script.sandbox)

export type options = types.options
export type proto = types.proto
export type compiled_function = (...any) -> ...any
export type stop_token = types.stop_token

const default_max_source_size = 16 * 1024 * 1024
const default_max_depth = 8000
const binary_signature = "\27Lua"

local function is_binary(chunk: string | buffer): boolean
	if type(chunk) == "buffer" then
		return buffer.len(chunk) >= 4 and buffer.readstring(chunk, 0, 4) == binary_signature
	end
	return string.sub(chunk, 1, 4) == binary_signature
end

local function chunk_name_for(source: string, options: options): string
	if options.chunk_name then
		return "=" .. options.chunk_name
	end
	return "=" .. lexer.chunk_id(source)
end

local function check_limit(name: string, value: number?)
	if value ~= nil and (type(value) ~= "number" or value ~= value or value <= 0) then
		error(string.format("vlua: option '%s' must be a positive number", name), 3)
	end
end

local function validate(options: options?): options
	if options == nil then
		return {}
	end
	if type(options) ~= "table" then
		error("vlua: options must be a table", 3)
	end
	check_limit("max_steps", options.max_steps)
	check_limit("timeout", options.timeout)
	check_limit("max_depth", options.max_depth)
	check_limit("max_source_size", options.max_source_size)
	return options
end

local function parse_source(source: string, options: options): proto
	local max_size = options.max_source_size or default_max_source_size
	if #source > max_size then
		error(string.format("source is too large (%d bytes, limit is %d)", #source, max_size), 0)
	end
	return parser.parse(source, chunk_name_for(source, options))
end

local function read_binary(chunk: string | buffer): proto
	local data = if type(chunk) == "buffer" then chunk else buffer.fromstring(chunk)
	local f = bytecode.undump(data)
	bytecode.verify(f)
	return f
end

-- compiles lua 5.1 source into a standard binary chunk (as a buffer)
local function compile(source: string, options: options?): buffer
	local opts = validate(options)
	if type(source) ~= "string" then
		error("vlua.compile: source must be a string", 2)
	end
	return bytecode.dump(parse_source(source, opts))
end

-- compiles (or reads) a chunk and wraps it in a callable function
local function load(chunk: string | buffer, options: options?): (compiled_function?, string?)
	local opts = validate(options)
	local chunk_type = type(chunk)
	if chunk_type ~= "string" and chunk_type ~= "buffer" then
		return nil, "vlua.load: chunk must be a string or buffer"
	end

	local ok, result = pcall(function(): compiled_function
		local f
		if is_binary(chunk) then
			if not opts.allow_bytecode then
				error("attempt to load a binary chunk (set allow_bytecode to enable)", 0)
			end
			f = read_binary(chunk)
		elseif chunk_type == "buffer" then
			f = parse_source(buffer.tostring(chunk :: buffer), opts)
		else
			f = parse_source(chunk :: string, opts)
		end

		local env
		if opts.env then
			env = opts.env
			if opts.fenv then
				for name, value in vm.fenv_library do
					if rawget(env, name) == nil then
						rawset(env, name, value)
					end
				end
			end
		elseif opts.fenv then
			local globals = table.clone(vm.fenv_library)
			for name, value in opts.globals or {} do
				globals[name] = value
			end
			env = sandbox.create_env(globals)
		else
			env = sandbox.create_env(opts.globals)
		end

		local realm: types.realm = {
			chunk_name = f.source,
			limited = opts.max_steps ~= nil or opts.timeout ~= nil or opts.stop_token ~= nil,
			max_steps = opts.max_steps or math.huge,
			timeout = opts.timeout,
			max_depth = opts.max_depth or default_max_depth,
			fenv = opts.fenv == true,
			root_env = env,
			stop_token = opts.stop_token,
		}
		return vm.wrap(f, env, realm)
	end)

	if ok then
		return result, nil
	end
	return nil, if type(result) == "string" then result else tostring(result)
end

-- legacy entry point: vlua(source, env, is_compiled)
local function legacy_call(_: any, source: string, env: { [any]: any }?, is_compiled: boolean?)
	return load(source, { env = env, allow_bytecode = is_compiled == true })
end

const vlua = {
	version = "2.0.0",
	load = load,
	compile = compile,
	create_env = sandbox.create_env,
	is_vlua_function = vm.is_closure,
	reset_limits = vm.reset_limits,
}

-- the metatable is frozen too, so nobody can swap __call out from under us
setmetatable(vlua, table.freeze({ __call = legacy_call }))
return table.freeze(vlua)
