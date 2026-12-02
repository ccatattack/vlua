# vlua

a lua 5.1 compiler and virtual machine written in luau. it runs anywhere, regardless of `LoadStringEnabled`.

vlua is an improved recreation of **vLua by reinitialized**. the original wrapped fione and yueliang behind a single `loadstring` style function. vlua 2 keeps that call style working, but replaces the internals with a new compiler, a new interpreter and a real api.

## install

with [rojo](https://rojo.space), sync this repo and `require` the `vlua` module. or copy the `src` folder into studio as a `ModuleScript` named `vlua` (the files in `src` become its children, `init.luau` is the module itself).

```
src/
  init.luau     public api
  types.luau    shared type definitions
  opcodes.luau  instruction layout and bit32 helpers
  lexer.luau    buffer based tokenizer
  code.luau     code generator
  parser.luau   parser, produces prototypes directly
  bytecode.luau lua 5.1 binary chunk reader / writer / verifier
  vm.luau       interpreter
  sandbox.luau  default global environments
```

## usage

```lua
local vlua = require(path.to.vlua)

local fn, err = vlua.load("print('hello from vlua')")
fn()
```

with options:

```lua
local fn, err = vlua.load(source, {
	chunk_name = "user_script",
	env = vlua.create_env({ require = require }),
	max_steps = 1_000_000,
	timeout = 0.5,
	fenv = true, -- vlua aware getfenv / setfenv
})
```

precompile once, load many times (bytecode is a `buffer`):

```lua
local bytecode = vlua.compile(source)
local fn = vlua.load(bytecode, { allow_bytecode = true })
```

the old call style still works:

```lua
local fn, err = vlua(source, env)
```

### api

| function | description |
|---|---|
| `vlua.load(chunk, options?)` | compiles (or reads) a chunk, returns `fn` or `nil, err` |
| `vlua.compile(source, options?)` | compiles source into a standard lua 5.1 binary chunk (`buffer`) |
| `vlua.create_env(globals?)` | creates a fresh global table, optionally with extra globals |
| `vlua.is_vlua_function(value)` | true if the value was created by vlua |
| `vlua.reset_limits()` | resets the step / time budget of the running coroutine (for yielding helpers) |

### options

| option | description |
|---|---|
| `chunk_name` | name shown in errors, defaults to `[string "..."]` |
| `env` | global table, defaults to a fresh sandbox |
| `globals` | extra globals merged into the default sandbox |
| `allow_bytecode` | accept precompiled bytecode (off by default) |
| `max_source_size` | bytes, defaults to 16 mb |
| `max_steps` | loop iterations and calls per entry, unlimited by default |
| `timeout` | seconds per entry, unlimited by default |
| `max_depth` | vm call depth per thread, defaults to 8000 |
| `fenv` | expose vlua aware `getfenv` / `setfenv` to the loaded code |
| `stop_token` | set `.stopped = true` to halt every closure of this load |

## what changed from vLua

- new lexer, parser and code generator (the parser and code generator are ports of the reference lua 5.1 `lparser` and `lcode`) that produce prototypes directly, with no bytecode string round trip
- a pre decoding register interpreter, with frames and register tables reused per call depth
- bytecode is a `buffer`, is bounds checked while reading, and is statically verified before it can run. loading it is off unless you pass `allow_bytecode`
- sandboxed default environment: no `getfenv`, `setfenv`, `loadstring`, `require`, `debug` or `newproxy` unless you opt in
- execution limits: `max_steps`, `timeout`, `max_depth` and `stop_token`
- `load` returns `nil, err` instead of throwing, and runtime errors carry the chunk name and line
- luau string interpolation in loaded source
- compiling is pure, so `vlua.compile` is safe to call from a desynchronized actor

## performance

measured in roblox studio (edit mode), comparing against the original vLua. median of several runs, same source and environment for both.

| test | vLua | vlua | speedup |
|---|---|---|---|
| recursive fib(24) | 286.5 ms | 33.1 ms | 8.7x |
| oop method calls (300k) | 550.4 ms | 79.9 ms | 6.9x |
| closures (100k) | 415.2 ms | 162.1 ms | 2.6x |
| numeric loop (2m iterations) | 419.0 ms | 166.0 ms | 2.5x |
| table fill, ipairs and pairs (200k) | 122.9 ms | 57.9 ms | 2.1x |
| string format, rep and concat (20k) | 24.6 ms | 17.2 ms | 1.4x |
| compile and load 16.7 kb of source | 21.9 ms | 5.3 ms | 4.2x |
| load 16.7 kb from bytecode | 3.3 ms | 1.0 ms | 3.3x |

enabling `max_steps` or `timeout` costs about 22%. `fenv` costs nothing measurable. bytecode loaded code runs at the same speed as source loaded code.

## known limitations

- no proper tail calls. a tail call still uses a vm frame, so very deep tail recursion hits `max_depth`
- `create_env` is not a hard sandbox against the roblox api: `game`, `workspace` and the datatypes are exposed. pass your own `env` if you need to restrict them
- lua 5.1 semantics. there is no `goto`, integer division or bitwise operators in the loaded source

## credits

- **vLua** by reinitialized, the module this project recreates
- [fione](https://github.com/Rerumu/FiOne) (rerumu) and yueliang (kein-hong man), which vLua was built on
- the reference lua 5.1 implementation
