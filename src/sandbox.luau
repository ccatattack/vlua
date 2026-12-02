--!strict
--!optimize 2
--[[
	vlua.sandbox
	builds global tables for loaded code.

	the default environment exposes the lua 5.1 standard library plus roblox
	datatypes and services, but leaves out anything that can reach outside the
	sandbox or tamper with other scripts: getfenv, setfenv, loadstring, require,
	debug, newproxy and the calling script. pass extra globals to opt back in.
]]

-- built once, shared (read only) by every environment
local base: { [string]: any } = {
	-- lua
	_VERSION = "Lua 5.1",
	assert = assert,
	error = error,
	ipairs = ipairs,
	next = next,
	pairs = pairs,
	pcall = pcall,
	xpcall = xpcall,
	print = print,
	select = select,
	tonumber = tonumber,
	tostring = tostring,
	type = type,
	unpack = table.unpack,
	rawequal = rawequal,
	rawget = rawget,
	rawset = rawset,
	rawlen = rawlen,
	setmetatable = setmetatable,
	getmetatable = getmetatable,
	gcinfo = gcinfo,

	math = math,
	string = string,
	table = table,
	coroutine = coroutine,
	bit32 = bit32,
	utf8 = utf8,
	buffer = buffer,
	os = table.freeze({
		clock = os.clock,
		time = os.time,
		date = os.date,
		difftime = os.difftime,
	}),

	-- roblox
	typeof = typeof,
	warn = warn,
	tick = tick,
	time = time,
	wait = wait,
	delay = delay,
	spawn = spawn,
	task = task,
	game = game,
	workspace = workspace,
	shared = shared,
	Enum = Enum,
	Instance = Instance,
	Axes = Axes,
	BrickColor = BrickColor,
	CFrame = CFrame,
	Color3 = Color3,
	ColorSequence = ColorSequence,
	ColorSequenceKeypoint = ColorSequenceKeypoint,
	DateTime = DateTime,
	Faces = Faces,
	Font = Font,
	NumberRange = NumberRange,
	NumberSequence = NumberSequence,
	NumberSequenceKeypoint = NumberSequenceKeypoint,
	OverlapParams = OverlapParams,
	PathWaypoint = PathWaypoint,
	PhysicalProperties = PhysicalProperties,
	Random = Random,
	Ray = Ray,
	RaycastParams = RaycastParams,
	Rect = Rect,
	Region3 = Region3,
	Region3int16 = Region3int16,
	SharedTable = SharedTable,
	TweenInfo = TweenInfo,
	UDim = UDim,
	UDim2 = UDim2,
	Vector2 = Vector2,
	Vector2int16 = Vector2int16,
	Vector3 = Vector3,
	Vector3int16 = Vector3int16,
}
table.freeze(base)

const locked = "the metatable is locked"

-- creates a fresh global table. writes stay local to it, reads fall back to the
-- shared base (plus `globals`, if given)
local function create_env(globals: { [string]: any }?): { [any]: any }
	local fallback: { [string]: any } = base
	if globals then
		local merged = table.clone(base)
		for name, value in globals do
			merged[name] = value
		end
		fallback = table.freeze(merged)
	end
	local env: { [any]: any } = setmetatable({}, { __index = fallback, __metatable = locked }) :: any
	env._G = env
	return env
end

return table.freeze({
	create_env = create_env,
	base = base,
})
