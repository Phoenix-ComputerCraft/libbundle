local process = require "system.process"
local util = require "system.util"
local bundle = require "bundle"

local args = assert(util.argparse({
    e = true, executable = "@e",
    z = true, zip = "@z"
}, ...))

local b
if args.z then
    b = bundle.load(args.z)
    return b:exec(args.e, table.unpack(args))
end
b = bundle.load(args[1])
process.fork(function(...) return b:exec(args.e, ...) end, table.unpack(args, 2, #args))
