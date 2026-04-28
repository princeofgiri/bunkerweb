local ngx = ngx
local base = require "resty.core.base"
local bwctx = require "bunkerweb.ctx"
local cjson = require "cjson"
local utils = require "bunkerweb.utils"

local open = io.open
local decode = cjson.decode
local encode = cjson.encode
local tostring = tostring
local get_phases = utils.get_phases
local get_request = base.get_request
local apply_ref = bwctx.apply_ref
local stash_ref = bwctx.stash_ref
local subsystem = ngx.config.subsystem
local var = ngx.var
local req = ngx.req
local shared = ngx.shared
local ip_is_global = utils.ip_is_global
local is_ipv4 = utils.is_ipv4
local is_ipv6 = utils.is_ipv6
local get_variable = utils.get_variable
local cdatastore = require "bunkerweb.datastore"
local datastore = cdatastore:new()
local internalstore = cdatastore:new(subsystem == "http" and shared.internalstore or shared.internalstore_stream)

local helpers = {}

helpers.load_plugin = function(json, all_variables)
	-- Open file
	local file, err, nb = open(json, "r")
	if not file then
		return false, "can't load JSON at " .. json .. " : " .. err .. " (nb = " .. tostring(nb) .. ")"
	end
	-- Decode JSON
	local ok, plugin = pcall(decode, file:read("*a"))
	file:close()
	if not ok then
		return false, "invalid JSON at " .. json .. " : " .. err
	end
	-- Check fields
	local missing_fields = {}
	local required_fields = { "id", "name", "description", "version", "settings", "stream" }
	for _, field in ipairs(required_fields) do
		if plugin[field] == nil then
			table.insert(missing_fields, field)
		end
	end
	if #missing_fields > 0 then
		return false, "missing field(s) " .. encode(missing_fields) .. " for JSON at " .. json
	end
	
	-- Selective Lua Loading Optimization
	if all_variables and plugin.id then
		local use_var = "USE_" .. plugin.id:upper()
		if all_variables[use_var] == "no" then
			return nil, "plugin " .. plugin.id .. " is globally disabled (" .. use_var .. "=no), skipping Lua load"
		end
	end

	-- Try require
	local plugin_lua, err = helpers.require_plugin(plugin.id)
	if plugin_lua == false then
		return false, err
	end
	-- Fill phases
	local phases = get_phases()
	plugin.phases = {}
	if plugin_lua then
		for _, phase in ipairs(phases) do
			if plugin_lua[phase] ~= nil then
				table.insert(plugin.phases, phase)
			end
		end
	end
	-- Return plugin
	return true, plugin
end

helpers.order_plugins = function(plugins)
	-- Extract orders
	local file, err, nb = open("/usr/share/bunkerweb/core/order.json", "r")
	if not file then
		return false, err .. " (nb = " .. tostring(nb) .. ")"
	end
	local ok, orders = pcall(decode, file:read("*a"))
	file:close()
	if not ok then
		return false, "invalid order.json : " .. err
	end
	-- Compute plugins/id/phases table
	local plugins_phases = {}
	for _, plugin in ipairs(plugins) do
		plugins_phases[plugin.id] = {}
		for _, phase in ipairs(plugin.phases) do
			plugins_phases[plugin.id][phase] = true
		end
	end
	-- Order result
	local result_orders = {}
	for _, phase in ipairs(get_phases()) do
		result_orders[phase] = {}
	end
	-- Fill order first
	for phase, order in pairs(orders) do
		for _, id in ipairs(order) do
			local plugin = plugins_phases[id]
			if plugin and plugin[phase] then
				table.insert(result_orders[phase], id)
				plugin[phase] = nil
			end
		end
	end
	-- Then append missing plugins to the end
	for _, phase in ipairs(get_phases()) do
		for id, plugin in pairs(plugins_phases) do
			if plugin[phase] then
				table.insert(result_orders[phase], id)
				plugin[phase] = nil
			end
		end
	end
	return true, result_orders
end

local loaded_plugins = {}

helpers.require_plugin = function(id)
	-- FAST PATH: worker-level module cache
	if loaded_plugins[id] ~= nil then
		return loaded_plugins[id], "require() call successful (cached)"
	end

	-- Require call
	local ok, plugin_lua = pcall(require, id .. "/" .. id)
	if not ok then
		if plugin_lua:match("not found") then
			loaded_plugins[id] = nil
			return nil, "plugin " .. id .. " doesn't have LUA code"
		end
		return false, "require error for plugin " .. id .. " : " .. plugin_lua
	end
	-- New call
	if plugin_lua.new == nil then
		return false, "missing new() method for plugin " .. id
	end
	-- Store in cache
	loaded_plugins[id] = plugin_lua
	-- Return plugin
	return plugin_lua, "require() call successful for plugin " .. id
end

helpers.new_plugin = function(plugin_lua, ctx)
	-- Context-level object cache
	if ctx and ctx.bw then
		ctx.bw.plugins = ctx.bw.plugins or {}
		if ctx.bw.plugins[plugin_lua.name] then
			return true, ctx.bw.plugins[plugin_lua.name]
		end
	end

	-- Require call
	local ok, plugin_obj = pcall(plugin_lua.new, plugin_lua, ctx)
	if not ok then
		return false, "new error for plugin " .. plugin_lua.name .. " : " .. plugin_obj
	end
	
	if ctx and ctx.bw then
		ctx.bw.plugins[plugin_lua.name] = plugin_obj
	end

	return true, plugin_obj
end

helpers.call_plugin = function(plugin, method)
	-- Check if method is present
	if plugin[method] == nil then
		return nil, "missing " .. method .. "() method for plugin " .. plugin:get_id()
	end
	-- Call method
	local ok, ret = pcall(plugin[method], plugin)
	if not ok then
		return false, plugin:get_id() .. ":" .. method .. "() failed : " .. ret
	end
	if ret == nil then
		return false, plugin:get_id() .. ":" .. method .. "() returned nil value"
	end
	-- Check values
	if type(ret) ~= "table" then
		return false, "return value must be a table"
	end
	if ret.ret == nil then
		return false, "missing required return value : ret"
	end
	if ret.msg == nil then
		return false, "missing required return value : msg"
	end
	-- Return
	return true, ret
end

helpers.fill_ctx = function(no_ref)
	-- Try to load saved ctx
	local request = get_request()
	if no_ref ~= true and request then
		apply_ref()
	end
	local ctx = ngx.ctx

	-- Instantiate bw table if missing
	if not ctx.bw then
		local data = {}
		if request then
			-- Common vars
			data.kind = subsystem
			data.remote_addr = var.remote_addr
			data.server_name = var.server_name or "_"
			data.time_local = var.time_local
			if subsystem == "http" then
				local mt = {
					__index = function(t, k)
						if k == "uri" then local v = var.uri; t[k] = v; return v end
						if k == "request_id" then local v = var.request_id; t[k] = v; return v end
						if k == "request_uri" then local v = var.request_uri; t[k] = v; return v end
						if k == "request_method" then local v = var.request_method; t[k] = v; return v end
						if k == "http_user_agent" then local v = var.http_user_agent; t[k] = v; return v end
						if k == "http_host" then local v = var.http_host; t[k] = v; return v end
						if k == "http_content_type" then local v = var.http_content_type; t[k] = v; return v end
						if k == "http_content_length" then local v = var.http_content_length; t[k] = v; return v end
						if k == "http_origin" then local v = var.http_origin; t[k] = v; return v end
						if k == "http_version" then local v = req.http_version(); t[k] = v; return v end
						if k == "start_time" then local v = req.start_time(); t[k] = v; return v end
						if k == "scheme" then local v = var.scheme; t[k] = v; return v end
						
						-- Lazy load IP data
						if k == "ip_is_global" then
							local ip_global = ip_is_global(t.remote_addr)
							local v = ip_global == nil and false or ip_global
							t[k] = v
							return v
						end
						if k == "ip_is_ipv4" then
							local v = is_ipv4(t.remote_addr)
							t[k] = v
							return v
						end
						if k == "ip_is_ipv6" then
							local v = is_ipv6(t.remote_addr)
							t[k] = v
							return v
						end
						
						return nil
					end
				}
				setmetatable(data, mt)
			end
		end
		-- Lazy stores (pre-instantiated at module level)
		data.internalstore = internalstore
		data.datastore = datastore
		-- Fill ctx
		ctx.bw = data
	end

	return true, "ctx filled", {}, ctx
end

helpers.save_ctx = function(ctx)
	if get_request() then
		stash_ref(ctx)
	end
end

function helpers.load_variables(all_variables, plugins)
	-- Extract settings from plugins and global ones
	local all_settings = {}
	for _, plugin in ipairs(plugins) do
		if plugin.settings then
			for setting, data in pairs(plugin.settings) do
				all_settings[setting] = data
			end
		end
	end
	local file = open("/usr/share/bunkerweb/settings.json")
	if not file then
		return false, "can't open settings.json"
	end
	local ok, settings = pcall(decode, file:read("*a"))
	file:close()
	if not ok then
		return false, "invalid settings.json : " .. settings
	end
	for setting, data in pairs(settings) do
		all_settings[setting] = data
	end
	-- Extract vars
	local variables = { ["global"] = {} }
	local multisite = all_variables["MULTISITE"] == "yes"
	local server_names = {}
	if multisite then
		for server_name in all_variables["SERVER_NAME"]:gmatch("%S+") do
			variables[server_name] = {}
			table.insert(server_names, server_name)
		end
	end
	for setting, data in pairs(all_settings) do
		if all_variables[setting] then
			variables["global"][setting] = all_variables[setting]
		end
		if data.multiple then
			for variable, value in pairs(all_variables) do
				local _, server_name, multiple_setting = variable:match("((%S*_?)(" .. setting .. "_%d+))")
				if multiple_setting then
					if multisite and server_name and server_name:match("%S+_$") then
						variables[server_name:sub(1, -2)][multiple_setting] = value
					else
						variables["global"][multiple_setting] = value
					end
				end
			end
		end
		if multisite then
			for _, server_name in ipairs(server_names) do
				local key = server_name .. "_" .. setting
				if all_variables[key] then
					variables[server_name][setting] = all_variables[key]
				end
			end
		end
	end
	return true, variables
end

return helpers
