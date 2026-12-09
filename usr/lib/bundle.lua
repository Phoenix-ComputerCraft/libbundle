local expect = require "system.expect"
local filesystem = require "system.filesystem"
local process = require "system.process"
local serialization = require "system.serialization"
local hascert, cert = pcall(require, "cert")
local sha2 = require "sha2"
local zip = require "zip"
local filetype

---@alias bundle_info {bundleVersion: number, type: "application"|"framework", identifier: string, displayName?: string, description?: string, version?: string, copyright?: string, icon?: string, categories?: string[], executable?: string, terminal?: boolean, systemLibraries: {name: string, package?: string, version?: string}[], minimumOSVersion?: string, signed?: boolean, fileTypes?: string[]}

local FileHandle = {}
local FileHandle_mt = {__name = "FILE*", __index = FileHandle}

function FileHandle:close()
    self._pos = nil
end

function FileHandle:lines(...)
    if self._pos == nil then error("attempt to use a closed file", 2) end
    local args = table.pack(...)
    return function() return self:read(table.unpack(args, 1, args.n)) end
end

function FileHandle:read(fmt, ...)
    if self._pos == nil then error("attempt to use a closed file", 2) end
    if self._pos > #self._data then return end
    local v
    if fmt == nil then fmt = "l" end
    if type(fmt) == "number" then
        v, self._pos = self._data:sub(self._pos, self._pos + fmt - 1), self._pos + fmt
    elseif type(fmt) == "string" then
        fmt = fmt:gsub("^%*", "")
        if fmt == "a" then
            v, self._pos = self._data:sub(self._pos), #self._data
        elseif fmt == "l" then
            v, self._pos = self._data:match("^([^\n]*)\n?()", self._pos)
        elseif fmt == "L" then
            v, self._pos = self._data:match("^([^\n]*\n?)()", self._pos)
        elseif fmt == "n" then
            v, self._pos = self._data:match("(%d+%.?%d*)()", self._pos)
            if v then v = tonumber(v) else self._pos = #self._data end
        else error("bad argument (invalid format '" .. fmt .. "')", 2) end
    else error("bad argument (expected string or number, got " .. type(fmt) .. ")", 2) end
    if select("#", ...) > 0 then return v, self:read(...)
    else return v end
end

function FileHandle:seek(whence, offset)
    if self._pos == nil then error("attempt to use a closed file", 2) end
    whence = whence or "cur"
    offset = offset or 0
    if whence == "set" then self._pos = offset + 1
    elseif whence == "cur" then self._pos = self._pos + offset
    elseif whence == "end" then self._pos = #self._data - offset
    else return nil, "Invalid whence" end
    return self._pos - 1
end

function FileHandle:setvbuf() end

---@class Bundle
---@field path? string The path to the bundle
---@field contents? {[string]: ZipEntry} The contents of the packed bundle
---@field info bundle_info The info.toml for the bundle
local Bundle = {}
local Bundle_mt = {__name = "Bundle", __index = Bundle}

--- Returns a file handle for the specified resource.
--- @param name string The resource to open
--- @return file* file The opened file
function Bundle:openResource(name)
    expect(1, name, "string")
    if self.path then return assert(io.open(filesystem.combine(self.path, "share", name), "rb")) end
    local node = self.contents.share
    if not node then error("No such file", 2) end
    for p in filesystem.combine(name):gmatch "[^/]+" do
        if node.type ~= "directory" then error("No such file", 2) end
        node = node.contents[p]
        if not node then error("No such file", 2) end
    end
    if node.type ~= "file" then error("Not a file", 2) end
    return setmetatable({_data = node.contents, _pos = 1}, FileHandle_mt)
end

--- Returns a list of files in a directory relative to the bundle.
--- @param path string The relative path to list
--- @return string[] files The files in the directory
function Bundle:list(path)
    expect(1, path, "string")
    if self.path then return filesystem.list(filesystem.combine(self.path, path)) end
    local node = self.contents
    for p in filesystem.combine(path):gmatch "[^/]+" do
        if not node[p] or node[p].type ~= "directory" then error("No such directory", 2) end
        node = node[p].contents
    end
    local retval = {}
    for k in pairs(node) do retval[#retval+1] = k end
    return retval
end

--- Starts a helper program inside the bundle's libexec folder.
--- @param executable string The helper to start
--- @param ... any Any parameters to pass
--- @return number pid The ID of the started process
function Bundle:startHelper(executable, ...)
    expect(1, executable, "string")
    if self.path then
        return process.fork(function(...)
            -- Preload bundle library so that bundle.main exists
            local bundle = require "bundle"
            bundle.main = self
            -- Set up package path
            package.path = filesystem.combine(self.path, "lib/?.lua;") .. filesystem.combine(self.path, "lib/?/init.lua;") .. _ENV.package.path
            package.libpath = filesystem.combine(self.path, "lib/lib?.a;") .. _ENV.package.libpath
            -- Execute
            return process.exec(filesystem.combine(self.path, "libexec", executable), ...)
        end, "libexec/" .. executable, ...)
    else
        return process.fork(function(...)
            -- Preload bundle library so that bundle.main exists
            local bundle = require "bundle"
            bundle.main = self
            -- Set up package searcher
            package.searchers[#package.searchers+1] = function(module)
                local node = self.contents.lib
                if not node then return nil, "no such directory " .. self.info.identifier .. "/lib" end
                local parts = {}
                for p in module:gmatch "[^%.]+" do parts[#parts+1] = p end
                local filePath = self.info.identifier .. "/lib/" .. table.concat(parts, "/") .. ".lua"
                local name = table.remove(parts)
                for _, p in ipairs(parts) do
                    if node.type ~= "directory" then return nil, "no such file " .. filePath end
                    node = node.contents[p]
                    if not node then return nil, "no such file " .. filePath end
                end
                local contents
                local d = node.contents[name]
                if d then
                    if d.type == "directory" and d.contents["init.lua"] and d.contents["init.lua"].type == "file" then
                        contents = d.contents["init.lua"].contents
                    elseif d.type == "file" then
                        contents = d.contents
                    else return nil, "no such file " .. filePath end
                elseif node.contents[name .. ".lua"] and node.contents[name .. ".lua"].type == "file" then
                    contents = node.contents[name .. ".lua"].contents
                else return nil, "no such file " .. filePath end
                return function(...) return assert(load(contents, "@" .. filePath, nil, _ENV))(...) end, filePath
            end
            -- Execute
            local bin = self.contents.libexec
            if not bin or bin.type ~= "directory" then error("No such executable", 2) end
            local file = bin.contents[executable] or bin.contents[executable .. ".lua"]
            if not file or file.type ~= "file" then error("No such executable", 2) end
            return assert(load(file.contents, "@" .. self.info.identifier .. "/libexec/" .. executable, nil, _ENV))(...)
        end, "libexec/" .. executable, ...)
    end
end

--- Returns the icon for the bundle at the specified size.
--- @param size number The size of the icon to get
--- @return string[][]|nil frame The frame for the icon, or `nil` if there is no icon
function Bundle:getIcon(size)
    expect(1, size, "number")
    if self.info.icon == nil then return nil end
    local ok, file = pcall(self.openResource, self, self.info.icon)
    if not ok then return nil end
    local data = file:read("*a")
    file:close()
    local img = serialization.lua.decode(data)
    for _, v in ipairs(img) do
        if #v == size then return v end
    end
    return nil
end

--- Executes the bundle using the executable specified (defaults to the executable listed in info.toml).
--- @param executable string|nil The executable name to run, or nil to pick the default executable
--- @param ... any Any arguments to pass to the executable
function Bundle:exec(executable, ...)
    local _ENV = process.getfenv()
    executable = expect(1, executable, "string", "nil") or self.info.executable or "init"
    -- Preload bundle library so that bundle.main exists
    local bundle = _ENV.require "bundle"
    bundle.main = self
    if self.path then
        -- Set up package path
        _ENV.package.path = filesystem.combine(self.path, "lib/?.lua;") .. filesystem.combine(self.path, "lib/?/init.lua;") .. _ENV.package.path
        _ENV.package.libpath = filesystem.combine(self.path, "lib/lib?.a;") .. _ENV.package.libpath
        -- Execute
        return process.exec(filesystem.combine(self.path, "bin", executable), ...)
    else
        -- Set up package searcher
        _ENV.package.searchers[#_ENV.package.searchers+1] = function(module)
            local node = self.contents.lib
            if not node then return nil, "no such directory " .. self.info.identifier .. "/lib" end
            local parts = {}
            for p in module:gmatch "[^%.]+" do parts[#parts+1] = p end
            local filePath = self.info.identifier .. "/lib/" .. table.concat(parts, "/") .. ".lua"
            local name = table.remove(parts)
            for _, p in ipairs(parts) do
                if node.type ~= "directory" then return nil, "no such file " .. filePath end
                node = node.contents[p]
                if not node then return nil, "no such file " .. filePath end
            end
            local contents
            local d = node.contents[name]
            if d then
                if d.type == "directory" and d.contents["init.lua"] and d.contents["init.lua"].type == "file" then
                    contents = d.contents["init.lua"].contents
                elseif d.type == "file" then
                    contents = d.contents
                else return nil, "no such file " .. filePath end
            elseif node.contents[name .. ".lua"] and node.contents[name .. ".lua"].type == "file" then
                contents = node.contents[name .. ".lua"].contents
            else return nil, "no such file " .. filePath end
            return function(...) return assert(load(contents, "@" .. filePath, nil, _ENV))(...) end, filePath
        end
        -- Execute
        local bin = self.contents.bin
        if not bin or bin.type ~= "directory" then error("No such executable", 2) end
        local file = bin.contents[executable] or bin.contents[executable .. ".lua"]
        if not file or file.type ~= "file" then error("No such executable", 2) end
        return process.exit(assert(load(file.contents, "@" .. self.info.identifier .. "/bin/" .. executable, nil, _ENV))(...))
    end
end

local function verifyPath(basePath, filePath, sigs)
    if filePath == "signature.p7s" then return true end
    local path = filesystem.combine(basePath, filePath)
    if filesystem.isDir(path) then
        for _, name in ipairs(filesystem.list(path)) do
            local ok, err = verifyPath(basePath, filesystem.combine(filePath, name), sigs)
            if not ok then return false, err end
        end
    else
        local file, err = io.open(path, "rb")
        if not file then return false, "Could not verify " .. filePath .. ": " .. err end
        local data = file:read("*a")
        file:close()
        local hash = sha2.sha256(data)
        if hash ~= sigs[filePath] then return false, "Could not verify " .. filePath .. ": Invalid hash" end
    end
    return true
end

local function verifyContents(contents, filePath, sigs)
    for k, v in pairs(contents) do
        if v.type == "directory" then
            local ok, err = verifyContents(v.contents, filesystem.combine(filePath, k), sigs)
            if not ok then return false, err end
        else
            local hash = sha2.sha256(v.contents)
            if hash ~= sigs[filePath] then return false, "Could not verify " .. filePath .. ": Invalid hash" end
        end
    end
    return true
end

--- Verifies whether the bundle has a valid signature.
--- @return boolean valid Whether the bundle is valid
--- @return string|nil reason A reason why the bundle isn't valid
function Bundle:verify()
    if not hascert then return false, "libcert is not installed" end
    local sig
    if self.path then
        local file, err = io.open(filesystem.combine(self.path, "signature.p7s"), "rb")
        if not file then return false, "Bundle doesn't have a signature" end
        sig = file:read("*a")
        file:close()
    else
        local file = self.contents["signature.p7s"]
        if not file or file.type ~= "file" then return false, "Bundle doesn't have a signature" end
        sig = file.contents
    end
    local ok, data = cert.verify(sig)
    if not ok then return false, data end
    local sigs = {}
    for line in data:gmatch "[^\n]+" do
        local hash, path = line:match "^(%x+)%s+(.+)$"
        if not hash or #hash ~= 64 then return false, "Signature manifest is malformed" end
        sigs[path] = sha2.hex_to_bin(hash)
    end
    if self.path then return verifyPath(self.path, "", sigs)
    else return verifyContents(self.contents, "", sigs) end
end

local bundle_lib = {}
---@type Bundle|nil
bundle_lib.main = nil

--- Loads a bundle at the specified path.
--- @param path string The path to the bundle to load
--- @return Bundle bundle The loaded bundle
function bundle_lib.load(path)
    expect(1, path, "string")
    if filesystem.isDir(path) then
        if not filesystem.isFile(filesystem.combine(path, "info.toml")) then error("Not a bundle", 2) end
        return setmetatable({
            path = filesystem.absolute(path),
            info = serialization.toml.load(filesystem.combine(path, "info.toml"))
        }, Bundle_mt)
    else
        local file = assert(io.open(path, "rb"))
        local data = file:read("*a")
        file:close()
        return bundle_lib.loadPacked(data)
    end
end

--- Loads a bundle from packed ZIP data.
--- @param data string The packed bundle to load
--- @return Bundle bundle The loaded bundle
function bundle_lib.loadPacked(data)
    expect(1, data, "string")
    if data:sub(1, 19) ~= "#!/usr/bin/open -z\n" then
        error("Not a bundle file", 2)
    end
    local contents = zip.load(data)
    if not contents["info.toml"] or contents["info.toml"].type ~= "file" then error("Not a bundle", 2) end
    return setmetatable({
        contents = contents,
        info = serialization.toml.decode(contents["info.toml"].contents)
    }, Bundle_mt)
end

--- Packs a bundle into a single executable ZIP file.
--- @param path string The path to the bundle
--- @return string data The packed contents
function bundle_lib.pack(path)
    if not filesystem.isDir(path) then error("Not an unpacked bundle", 2) end
    if not filesystem.isFile(filesystem.combine(path, "info.toml")) then error("Not a bundle", 2) end
    local files = zip.readdir(path)
    local data = "#!/usr/bin/open -z\n"
    return data .. zip.pack(files, #data)
end

--- Thins a bundle's libraries using installed system libraries.
--- @param path string The path to the bundle
function bundle_lib.thin(path)

end

--- Operates like `process.start`, but will also run a bundle.
--- @param path string The path to the file or bundle to run
--- @param ... any Any arguments to pass to the executable
--- @return number pid The PID of the new process
function bundle_lib.start(path, ...)
    if filesystem.isDir(path) and filesystem.isFile(filesystem.combine(path, "info.toml")) then
        local bundle = bundle_lib.load(path)
        return process.fork(function(...)
            return bundle:exec(nil, ...)
        end, "=" .. (bundle.info.displayName or bundle.info.identifier), ...)
    else return process.start(path, ...) end
end

--- Operates like `process.start`, but will also run a bundle.
--- This will additionally open a terminal window for plain files and terminal
--- bundles, if `/usr/apps/Terminal.app` is available.
--- @param path string The path to the file or bundle to run
--- @param ... any Any arguments to pass to the executable
--- @return number pid The PID of the new process
function bundle_lib.startWindow(path, ...)
    -- TODO: better packed bundle detection
    if (filesystem.isDir(path) and filesystem.isFile(filesystem.combine(path, "info.toml"))) or (filesystem.isFile(path) and path:match "%.appz$") then
        local bundle = bundle_lib.load(path)
        if bundle.info.terminal then
            local term = bundle_lib.load("/usr/apps/Terminal.app")
            return process.fork(function(...)
                return term:exec(nil, "--open", filesystem.combine(path, "bin", bundle.info.executable), ...)
            end, "=" .. (bundle.info.displayName or bundle.info.identifier), ...)
        else
            return process.fork(function(...)
                return bundle:exec(nil, ...)
            end, "=" .. (bundle.info.displayName or bundle.info.identifier), ...)
        end
    elseif filesystem.isDir("/usr/apps/Terminal.app") and filesystem.isFile("/usr/apps/Terminal.app/info.toml") then
        local bundle = bundle_lib.load("/usr/apps/Terminal.app")
        return process.fork(function(...)
            return bundle:exec(nil, "--open", path, ...)
        end, "=" .. (bundle.info.displayName or bundle.info.identifier), ...)
    else return process.start(path, ...) end
end

function bundle_lib.getDefaultApp(mimeType)

end

function bundle_lib.setDefaultApp(mimeType, identifier)

end

--- Opens a file using its default application.
--- If no default is set, it will be opened with some available app.
--- @param path string The path to the file to open
--- @return number|nil pid The process ID of the opened app
function bundle_lib.open(path)
    expect(1, path, "string")
    if not filetype then
        filetype = require "filetype"
        filetype.readDefinitions()
        filetype.searchApplications()
    end
    local typ = filetype.getFileType(path)
    if typ.mime == "application/x-lua" or typ.mime == "application/x-phoenix-bundle" or typ.mime == "application/x-phoenix-packed-bundle" then
        return bundle_lib.startWindow(path)
    else
        local app = bundle_lib.getDefaultApp(typ.mime)
        if app then
            return bundle_lib.startWindow(app.path, "--open", path)
        else
            local apps = filetype.getAppsForMIMEType(typ.mime)
            if #apps == 0 then return nil end
            return bundle_lib.startWindow(apps[1].path, "--open", path)
        end
    end
end

return bundle_lib
