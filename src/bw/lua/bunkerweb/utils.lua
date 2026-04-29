local ngx = ngx
local cdatastore = require "bunkerweb.datastore"
local clogger = require "bunkerweb.logger"
local mmdb = require "bunkerweb.mmdb"

local cjson = require "cjson"
local ipmatcher = require "resty.ipmatcher"
local resolver = require "resty.dns.resolver"
local session = require "resty.session"

local logger = clogger:new("UTILS")
local datastore = cdatastore:new()

local var = ngx.var
local ERR = ngx.ERR
local INFO = ngx.INFO
local WARN = ngx.WARN
local null = ngx.null
local subsystem = ngx.config.subsystem
local encode = cjson.encode
local decode = cjson.decode
local internalstore = cdatastore:new(subsystem == "http" and ngx.shared.internalstore or ngx.shared.internalstore_stream)
local INFO = ngx.INFO
local WARN = ngx.WARN
local null = ngx.null
local re_match = ngx.re.match
local get_phase = ngx.get_phase
local kill = ngx.thread.kill
local ipmatcher_new = ipmatcher.new
local parse_ipv4 = ipmatcher.parse_ipv4
local parse_ipv6 = ipmatcher.parse_ipv6
local encode = cjson.encode
local decode = cjson.decode

-- Module-level variables cache (1.6.9-tuning performance optimization)
local _vars_cache = nil
local _is_multisite = false

local function get_cached_variables()
	if _vars_cache then
		return _vars_cache, nil
	end
	local variables, err = internalstore:get("variables", true)
	if not variables then
		return nil, "can't access variables from internalstore : " .. err
	end
	_vars_cache = variables
	_is_multisite = variables["global"]["MULTISITE"] == "yes"
	return _vars_cache, nil
end

local open = io.open
local char = string.char
local random = math.random
local session_start = session.start
local tonumber = tonumber

local utils = {}

local _clean_ip_cache = {}
local _clean_ip_cache_ttl = 5

math.randomseed(os.time())

local cached_use_redis = nil
local last_redis_check = 0

utils.get_variable = function(variable, site_search, ctx)
	-- Default site search to true
	if site_search == nil then
		site_search = true
	end
	-- Get variables from module-level cache
	local variables, err = get_cached_variables()
	if not variables then
		return nil, err
	end
	local value = variables["global"][variable]
	-- Site search case
	if site_search and _is_multisite then
		local server_name
		if ctx and ctx.bw then
			server_name = ctx.bw.server_name
		else
			server_name = var.server_name
		end
		if variables[server_name] then
			value = variables[server_name][variable]
		end
	end
	return value, "success"
end

local cached_plugins_order = nil
local last_order_check = 0

local server_orders_cache = {}

utils.get_plugins_order = function(ctx)
	local now = ngx.now()
	if not cached_plugins_order or now - last_order_check > 5 then
		local order, err = internalstore:get("plugins_order", true)
		if order then
			cached_plugins_order = order
			last_order_check = now
			server_orders_cache = {} -- invalidate cache
		else
			return nil, err
		end
	end

	-- Identify server name for caching
	local server_name = "_"
	if ctx and ctx.bw and ctx.bw.server_name then
		server_name = ctx.bw.server_name
	end
	
	-- If we have it cached for this server, return immediately
	if server_orders_cache[server_name] then
		return server_orders_cache[server_name]
	end

	-- Build site-specific order
	local site_order = {}
	for phase, plugins in pairs(cached_plugins_order) do
		site_order[phase] = {}
		for _, plugin_id in ipairs(plugins) do
			local use_var = "USE_" .. string.upper(plugin_id)
			-- Call get_variable directly; it will fetch from _vars_cache
			local use_val = utils.get_variable(use_var, true, ctx)
			-- If variable doesn't exist (e.g. misc), use_val will be nil. We default to loaded.
			if use_val == nil or use_val == "yes" then
				table.insert(site_order[phase], plugin_id)
			end
		end
	end

	-- Cache for this worker
	server_orders_cache[server_name] = site_order
	return site_order
end

utils.has_variable = function(variable, value)
	-- Get variables from module-level cache
	local variables, err = get_cached_variables()
	if not variables then
		return nil, "can't access variables " .. variable .. " from internalstore : " .. err
	end
	-- Multisite case
	local multisite = variables["global"]["MULTISITE"] == "yes"
	if multisite then
		local servers = variables["global"]["SERVER_NAME"]
		-- Check each server
		for server in servers:gmatch("%S+") do
			if variables[server][variable] == value then
				return true, "success"
			end
		end
		if servers ~= "" then
			return false, "success"
		end
	end
	return variables["global"][variable] == value, "success"
end

utils.has_not_variable = function(variable, value)
	-- Get variables from module-level cache
	local variables, err = get_cached_variables()
	if not variables then
		return nil, "can't access variables " .. variable .. " from internalstore : " .. err
	end
	-- Multisite case
	local multisite = variables["global"]["MULTISITE"] == "yes"
	if multisite then
		local servers = variables["global"]["SERVER_NAME"]
		-- Check each server
		for server in servers:gmatch("%S+") do
			if variables[server][variable] ~= "value" then
				return true, "success"
			end
		end
		if servers ~= "" then
			return false, "success"
		end
	end
	return variables["global"][variable] ~= value, "success"
end

utils.get_multiple_variables = function(vars)
	local variables, err = get_cached_variables()
	if not variables then
		return nil, "can't access variables " .. vars .. " from internalstore : " .. err
	end
	local result = {}
	-- Loop on scoped vars
	for scope, scoped_vars in pairs(variables) do
		result[scope] = {}
		-- Loop on vars
		for variable, value in pairs(scoped_vars) do
			for _, tvar in ipairs(vars) do
				if variable:find("^" .. tvar .. "_?[0-9]*$") then
					result[scope][variable] = value
				end
			end
		end
	end
	return result
end

utils.is_ip_in_networks = function(ip, networks)
	-- Instantiate ipmatcher
	local ipm, err = ipmatcher_new(networks)
	if not ipm then
		return nil, "can't instantiate ipmatcher : " .. err
	end
	-- Match
	local matched, err = ipm:match(ip)
	if err then
		return nil, "can't check ip : " .. err
	end
	return matched
end

utils.is_ipv4 = function(ip)
	return parse_ipv4(ip)
end

utils.is_ipv6 = function(ip)
	return parse_ipv6(ip)
end

local ip_global_matcher = nil

utils.ip_is_global = function(ip)
	-- Check if matcher is already instantiated
	if not ip_global_matcher then
		-- Reserved, non public IPs
		local reserved_ips = {
			"0.0.0.0/8",
			"10.0.0.0/8",
			"100.64.0.0/10",
			"127.0.0.0/8",
			"169.254.0.0/16",
			"172.16.0.0/12",
			"192.0.0.0/24",
			"192.88.99.0/24",
			"192.168.0.0/16",
			"198.18.0.0/15",
			"198.51.100.0/24",
			"203.0.113.0/24",
			"224.0.0.0/4",
			"233.252.0.0/24",
			"240.0.0.0/4",
			"255.255.255.255/32",
			"::/128",
			"::1/128",
			"::ffff:0:0/96",
			"::ffff:0:0:0/96",
			"64:ff9b::/96",
			"64:ff9b:1::/48",
			"100::/64",
			"2001:0000::/32",
			"2001:20::/28",
			"2001:db8::/32",
			"2002::/16",
			"fc00::/7",
			"fe80::/10",
			"ff00::/8",
		}
		local err
		ip_global_matcher, err = ipmatcher_new(reserved_ips)
		if not ip_global_matcher then
			return nil, "can't instantiate ipmatcher : " .. err
		end
	end
	-- Match
	local matched, err = ip_global_matcher:match(ip)
	if err then
		return nil, "can't check ip : " .. err
	end
	return not matched, "success"
end

utils.get_integration = function(ctx)
	-- Check if already in ctx
	if ctx and ctx.bw.integration then
		return ctx.bw.integration
	end
	-- Check if already in datastore
	local integration, _ = datastore:get("misc_integration", true)
	if integration then
		return integration
	end
	local variables, err = datastore:get("variables", true)
	if not variables then
		logger:log(ERR, "can't get variables from datastore : " .. err)
		return "unknown"
	end
	-- Swarm
	if variables["global"]["SWARM_MODE"] == "yes" then
		integration = "swarm"
	else
		-- Kubernetes
		if variables["global"]["KUBERNETES_MODE"] == "yes" then
			integration = "kubernetes"
		else
			-- Autoconf
			if variables["global"]["AUTOCONF_MODE"] == "yes" then
				integration = "autoconf"
			else
				-- Already present (e.g. : linux)
				local f, _ = open("/usr/share/bunkerweb/INTEGRATION", "r")
				if f then
					integration = f:read("*a"):gsub("[\n\r]", "")
					f:close()
				else
					f, _ = open("/etc/os-release", "r")
					if f then
						local data = f:read("*a")
						f:close()
						-- Docker
						if data:find("Alpine") then
							integration = "docker"
						end
						-- Strange case ...
					else
						integration = "unknown"
					end
				end
			end
		end
	end
	-- Save integration
	local ok, err = datastore:set("misc_integration", integration, nil, true)
	if not ok then
		logger:log(ERR, "can't cache integration to datastore : " .. err)
	end
	if ctx then
		ctx.bw.integration = integration
	end
	return integration
end

utils.get_version = function(ctx)
	-- Check if already in ctx
	if ctx and ctx.bw.version then
		return ctx.bw.version
	end
	-- Check if already in datastore
	local version, _ = datastore:get("misc_version", true)
	if version then
		return version
	end
	-- Read VERSION file
	local f, err = open("/usr/share/bunkerweb/VERSION", "r")
	if not f then
		logger:log(ERR, "can't read VERSION file : " .. err)
		return nil
	end
	version = f:read("*a"):gsub("[\n\r]", "")
	f:close()
	-- Save version
	local ok, err = datastore:set("misc_version", version, nil, true)
	if not ok then
		logger:log(ERR, "can't cache version to datastore : " .. err)
	end
	if ctx then
		ctx.bw.version = version
	end
	return version
end

utils.get_reason = function(ctx)
	-- ngx.ctx
	if ctx and ctx.bw and ctx.bw.reason then
		return ctx.bw.reason, ctx.bw.reason_data or {}
	end
	-- ngx.var
	local var_reason = var.reason
	if var_reason and var_reason ~= "" then
		local reason_data = {}
		local var_reason_data = var.reason_data
		if var_reason_data and reason_data ~= "" then
			local ok, data = pcall(decode, var_reason_data)
			if ok then
				reason_data = data
			end
		end
		return var_reason, reason_data
	end
	-- os.getenv
	if os.getenv("REASON") == "modsecurity" then
		return "modsecurity", {}
	end
	-- datastore ban
	local ip
	if ctx and ctx.bw then
		ip = ctx.bw.remote_addr
	else
		ip = var.remote_addr
	end
	local banned, _ = datastore:get("bans_ip_" .. ip)
	if banned then
		local ok, ban_data = pcall(decode, banned)
		if ok then
			banned = ban_data["reason"]
		end
		return banned, {}
	end
	-- unknown
	if ngx.status == utils.get_deny_status() then
		return "unknown", {}
	end
	return nil
end

utils.set_reason = function(reason, reason_data, ctx)
	if ctx and ctx.bw then
		ctx.bw.reason = reason or "unknown"
		ctx.bw.reason_data = reason_data or {}
	end
	if var.reason then
		var.reason = reason
		if var.reason_data then
			var.reason_data = encode(reason_data or {})
		end
	end
end

utils.is_whitelisted = function(ctx)
	-- ngx.ctx
	if ctx and ctx.bw and ctx.bw.is_whitelisted then
		return ctx.bw.is_whitelisted == "yes"
	end
	-- ngx.var
	if var.is_whitelisted and var.is_whitelisted == "yes" then
		return true
	end
	return false
end

utils.get_resolvers = function()
	-- Get resolvers from datastore if existing
	local resolvers, _ = datastore:get("misc_resolvers", true)
	if resolvers then
		return resolvers
	end
	-- Otherwise extract DNS_RESOLVERS variable
	local variables, err = datastore:get("variables", true)
	if not variables then
		logger:log(ERR, "can't get variables from datastore : " .. err)
		return "unknown"
	end
	-- Make table for resolver1 resolver2 ... string
	resolvers = {}
	for str_resolver in variables["global"]["DNS_RESOLVERS"]:gmatch("%S+") do
		table.insert(resolvers, str_resolver)
	end
	-- Add it to the datastore
	local ok, err = datastore:set("misc_resolvers", resolvers, nil, true)
	if not ok then
		logger:log(ERR, "can't save misc_resolvers to datastore : " .. err)
	end
	return resolvers
end

utils.get_rdns = function(ip, ctx, pool)
	-- Check cache
	local cachestore = utils.new_cachestore(ctx, pool)
	local ok, value = cachestore:get("rdns_" .. ip)
	if not ok then
		logger:log(ERR, "can't get rdns from cachestore : " .. value)
	elseif value then
		return decode(value), "success"
	end
	-- Get resolvers
	local resolvers, err = utils.get_resolvers()
	if not resolvers then
		return false, err
	end
	-- Instantiate resolver
	local rdns, err = resolver:new {
		nameservers = resolvers,
		retrans = 1,
		timeout = 1000,
	}
	if not rdns then
		return false, err
	end
	-- Our results
	local ptrs = {}
	local ret_err = "success"
	-- Do rDNS query
	local answers, err = rdns:reverse_query(ip)
	if not answers then
		logger:log(ERR, "error while doing reverse DNS query for " .. ip .. " : " .. err)
		ret_err = err
	else
		if answers.errcode then
			ret_err = answers.errstr
		end
		-- Extract all PTR
		for _, answer in ipairs(answers) do
			if answer.ptrdname then
				table.insert(ptrs, answer.ptrdname)
			end
		end
	end
	-- Save to cache
	ok, err = cachestore:set("rdns_" .. ip, encode(ptrs), 3600)
	if not ok then
		logger:log(ERR, "can't set rdns into cachestore : " .. err)
	end
	return ptrs, ret_err
end

utils.get_ips = function(fqdn, ipv6, ctx, pool)
	-- Check cache
	local cachestore = utils.new_cachestore(ctx, pool)
	local ok, value = cachestore:get("dns_" .. fqdn)
	if not ok then
		logger:log(ERR, "can't get dns from cachestore : " .. value)
	elseif value then
		return decode(value), "success"
	end
	-- By default perform ipv6 lookups (only if USE_IPV6=yes)
	if ipv6 == nil then
		ipv6 = true
	end
	-- Get resolvers
	local resolvers, err = utils.get_resolvers()
	if not resolvers then
		return false, err
	end
	-- Instantiante resolver
	local res, err = resolver:new {
		nameservers = resolvers,
		retrans = 1,
		timeout = 1000,
	}
	if not res then
		return false, err
	end
	-- Get query types : AAAA and A if using IPv6 / only A if not using IPv6
	local qtypes = {}
	if ipv6 then
		-- luacheck: ignore 421
		local use_ipv6, err = utils.get_variable("USE_IPV6", false)
		if not use_ipv6 then
			logger:log(ERR, "can't get USE_IPV6 variable " .. err)
		elseif use_ipv6 == "yes" then
			table.insert(qtypes, res.TYPE_AAAA)
		end
	end
	table.insert(qtypes, res.TYPE_A)
	-- Loop on qtypes
	local res_answers = {}
	local res_errors = {}
	local ans_errors = {}
	local answers
	for _, qtype in ipairs(qtypes) do
		-- Query FQDN
		answers, err = res:query(fqdn, { qtype = qtype }, {})
		local qtype_str = qtype == res.TYPE_AAAA and "AAAA" or "A"
		if not answers then
			res_errors[qtype_str] = err
		elseif answers.errcode then
			ans_errors[qtype_str] = answers.errstr
		else
			table.insert(res_answers, answers)
		end
	end
	for qtype, error in pairs(res_errors) do
		logger:log(ERR, "error while doing " .. qtype .. " DNS query for " .. fqdn .. " : " .. error)
	end
	-- Extract all IPs
	local ips = {}
	-- luacheck: ignore 421
	for _, answers in ipairs(res_answers) do
		for _, answer in ipairs(answers) do
			if answer.address then
				table.insert(ips, answer.address)
			end
		end
	end
	-- Save to cache
	ok, err = cachestore:set("dns_" .. fqdn, encode(ips), 3600)
	if not ok then
		logger:log(ERR, "can't set dns into cachestore : " .. err)
	end
	return ips, encode(res_errors) .. " " .. encode(ans_errors)
end

utils.get_country = function(ip)
	-- Check if mmdb is loaded
	if not mmdb.country_db then
		return false, "mmdb country not loaded"
	end
	-- Perform lookup
	local ok, result, err = pcall(mmdb.country_db.lookup, mmdb.country_db, ip)
	if not ok then
		return nil, result
	end
	if not result then
		return nil, err
	end
	return result.country.iso_code, "success"
end

utils.get_asn = function(ip)
	-- Check if mmdp is loaded
	if not mmdb.asn_db then
		return false, "mmdb asn not loaded"
	end
	-- Perform lookup
	local ok, result, err = pcall(mmdb.asn_db.lookup, mmdb.asn_db, ip)
	if not ok then
		return nil, result
	end
	if not result then
		return nil, err
	end
	return result.autonomous_system_number, "success"
end

utils.rand = function(nb, no_numbers)
	local charset = {}
	-- lowers, uppers and numbers
	if not no_numbers then
		for i = 48, 57 do
			table.insert(charset, char(i))
		end
	end
	for i = 65, 90 do
		table.insert(charset, char(i))
	end
	for i = 97, 122 do
		table.insert(charset, char(i))
	end
	local result = ""
	for _ = 1, nb do
		result = result .. charset[random(1, #charset)]
	end
	return result
end

utils.get_deny_status = function()
	if subsystem == "http" then
		local variables, err = datastore:get("variables", true)
		if not variables then
			logger:log(ERR, "can't get variables from datastore : " .. err)
			return 403
		end
		return tonumber(variables["global"]["DENY_HTTP_STATUS"])
	end
	return 444
end

utils.get_session = function(ctx)
	-- Return session from ctx if already there
	if ctx.bw.sessions_session then
		return ctx.bw.sessions_session
	end
	-- Open/create and do an optional refresh
	local err, exists, refreshed
	session, err, exists, refreshed = session_start()
	if not session then
		return nil, err
	end
	if err then
		logger:log(WARN, "can't open session : " .. err)
	end
	local checks = {
		["IP"] = ctx.bw.remote_addr,
		["USER_AGENT"] = ctx.bw.http_user_agent or "",
	}
	if exists then
		logger:log(INFO, "opening an existing session")
		if refreshed then
			logger:log(INFO, "existing session refreshed")
		end
		-- Get metadata
		local metadata = session:get("metadata")
		if metadata then
			-- Check if session passes the checks
			for check, value in pairs(checks) do
				local check_value
				check_value, err = utils.get_variable("SESSIONS_CHECK_" .. check, false, nil)
				if not check_value then
					logger:log(ERR, "error while getting variable SESSIONS_CHECK_" .. check .. " : " .. err)
				elseif check_value == "yes" and value ~= metadata[check] then
					logger:log(WARN, "session check failed : " .. check .. "!=" .. metadata[check])
					session:clear_request_cookie()
					local ok
					ok, err = session:destroy()
					if not ok then
						return nil, err
					end
					return utils.get_session(ctx)
				end
			end
		end
	else
		logger:log(INFO, "creating a new session")
		session:set("metadata", checks)
		ctx.bw.sessions_updated = true
	end
	ctx.bw.sessions_session = session
	return session
end

utils.save_session = function(ctx)
	if ctx.bw.sessions_session then
		if ctx.bw.sessions_updated then
			local ok, err = ctx.bw.sessions_session:save()
			if not err then
				err = "session saved"
			end
			return ok, err
		else
			return true, "session not updated"
		end
	else
		return true, "no session"
	end
end

utils.is_banned = function(ip, ctx)
	-- FASTEST PATH: module-level pure Lua table cache
	local now = ngx.now()
	local cached_clean_until = _clean_ip_cache[ip]
	if cached_clean_until and cached_clean_until > now then
		return false, "not banned"
	elseif cached_clean_until then
		_clean_ip_cache[ip] = nil -- cleanup expired
	end

	-- FAST PATH: worker-level LRU lookup (resty.lrucache in datastore.lua)
	local result, err = datastore:get("bans_ip_" .. ip, true)
	if result then
		if result == "CLEAN" then
			_clean_ip_cache[ip] = now + _clean_ip_cache_ttl
			return false, "not banned"
		end
		local ok, ban_data = pcall(decode, result)
		if ok then
			result = ban_data["reason"]
		end
		if result == "CLEAN" then
			return false, "not banned"
		end
		local ttl
		ok, ttl = datastore:ttl("bans_ip_" .. ip)
		if not ok then
			return true, result, -1
		end
		return true, result, ttl
	end

	-- Check SHM (datastore)
	result, err = datastore:get("bans_ip_" .. ip)
	if result and err ~= "not found" then
		-- Populate worker-level LRU for 5s (same as Redis re-check)
		datastore:set("bans_ip_" .. ip, result, 5, true)
		if result == "CLEAN" then
			return false, "not banned"
		end
		local ok, ban_data = pcall(decode, result)
		if ok then
			result = ban_data["reason"]
		end
		if result == "CLEAN" then
			return false, "not banned"
		end
		local ttl
		ok, ttl = datastore:ttl("bans_ip_" .. ip)
		if not ok then
			return true, result, -1
		end
		return true, result, ttl
	end
	-- Redis case
	local use_redis, err = utils.get_variable("USE_REDIS", false)
	if not use_redis then
		use_redis = "no"
	end
	if use_redis ~= "yes" then
		-- Cache clean IP in worker LRU and module-level table to bypass SHM/Redis checks entirely next time
		datastore:set("bans_ip_" .. ip, "CLEAN", 5, true)
		_clean_ip_cache[ip] = ngx.now() + _clean_ip_cache_ttl
		return false, "not banned"
	end
	-- Connect
	local clusterstore
	if ctx and ctx.bw and ctx.bw.clusterstore then
		clusterstore = ctx.bw.clusterstore
	else
		clusterstore = require "bunkerweb.clusterstore":new()
		if ctx and ctx.bw then
			ctx.bw.clusterstore = clusterstore
		end
	end
	local ok, err = clusterstore:connect(true)
	if not ok then
		return nil, "can't connect to redis server : " .. err
	end
	-- Redis atomic script : GET+TTL
	local redis_script = [[
		local ret_get = redis.pcall("GET", KEYS[1])
		if type(ret_get) == "table" and ret_get["err"] ~= nil then
			redis.log(redis.LOG_WARNING, "access GET error : " .. ret_get["err"])
			return ret_get
		end
		local ret_ttl = nil
		if ret_get ~= nil then
			ret_ttl = redis.pcall("TTL", KEYS[1])
			if type(ret_ttl) == "table" and ret_ttl["err"] ~= nil then
				redis.log(redis.LOG_WARNING, "access TTL error : " .. ret_ttl["err"])
				return ret_ttl
			end
		end
		return {ret_get, ret_ttl}
	]]
	-- Execute redis script
	local data, err = clusterstore:call("eval", redis_script, 1, "bans_ip_" .. ip)
	if not data then
		clusterstore:close()
		return nil, "redis call error : " .. err
	elseif data.err then
		clusterstore:close()
		return nil, "redis script error : " .. data.err
	elseif data[1] ~= null then
		clusterstore:close()
		-- Update local cache
		ok, err = datastore:set("bans_ip_" .. ip, data[1], data[2])
		if not ok then
			return nil, "datastore:set() error : " .. err
		end
		local ban_data
		ok, ban_data = pcall(decode, data[1])
		if ok then
			data[1] = ban_data["reason"]
		end
		local ttl = data[2]
		if ttl < 0 then
			ttl = 0
		end
		return true, data[1], ttl
	end
	clusterstore:close()
	-- Cache clean IP in SHM
	ok, err = datastore:set("bans_ip_" .. ip, "CLEAN", 5)
	if not ok then
		logger:log(ERR, "can't cache clean IP status to datastore : " .. err)
	end
	-- Cache clean IP in worker LRU and module-level table
	datastore:set("bans_ip_" .. ip, "CLEAN", 5, true)
	_clean_ip_cache[ip] = ngx.now() + _clean_ip_cache_ttl
	return false, "not banned"
end


utils.add_ban = function(ip, reason, ttl)
	-- Set on local datastore
	local ban_data = encode({
		reason = reason,
		date = os.time(),
	})
	local ok, err = datastore:set("bans_ip_" .. ip, ban_data, ttl)
	if not ok then
		return false, "datastore:set() error : " .. err
	end
	-- Set on redis
	local use_redis, err = utils.get_variable("USE_REDIS", false)
	if not use_redis then
		use_redis = "no"
	end
	if use_redis ~= "yes" then
		return true, "success"
	end
	-- Connect
	local clusterstore = require "bunkerweb.clusterstore":new()
	ok, err = clusterstore:connect()
	if not ok then
		return false, "can't connect to redis server : " .. err
	end
	-- SET call
	ok, err = clusterstore:call("set", "bans_ip_" .. ip, ban_data, "EX", ttl)
	if not ok then
		clusterstore:close()
		return false, "redis SET failed : " .. err
	end
	clusterstore:close()
	return true, "success"
end

utils.new_cachestore = function(ctx, pool)
	-- Check if redis is used
	local use_redis, err = utils.get_variable("USE_REDIS", false)
	if not use_redis then
		use_redis = "no"
	end
	-- Instantiate
	return require "bunkerweb.cachestore":new(use_redis == "yes", ctx, pool == nil or pool)
end

utils.regex_match = function(str, regex, options)
	local all_options = "o"
	if options then
		all_options = all_options .. options
	end
	local match, err = re_match(str, regex, all_options)
	if err then
		logger:log(ERR, "error while matching regex " .. regex .. "with string " .. str)
		return nil
	end
	return match
end

utils.get_phases = function()
	return {
		"init",
		"init_worker",
		"set",
		"rewrite",
		"access",
		"content",
		"ssl_certificate",
		"header",
		"log",
		"preread",
		"log_stream",
		"log_default",
		"timer",
		"init_workers",
	}
end

utils.is_cosocket_available = function()
	local phases = {
		"timer",
		"rewrite",
		"access",
		"content",
		"ssl_certificate",
		"preread",
	}
	local current_phase = get_phase()
	for _, phase in ipairs(phases) do
		if current_phase == phase then
			return true
		end
	end
	return false
end

utils.kill_all_threads = function(threads)
	for _, thread in ipairs(threads) do
		local ok, err = kill(thread)
		if not ok then
			logger:log(ERR, "error while killing thread : " .. err)
		end
	end
end

utils.get_ctx_obj = function(obj, ctx)
	local vctx = ctx or ngx.ctx
	if vctx and vctx.bw then
		return vctx.bw[obj]
	end
	return nil
end

utils.read_files = function(files)
	local data = {}
	for _, file in ipairs(files) do
		local f, err = open(file, "r")
		if not f then
			return false, file .. " = " .. err
		end
		table.insert(data, f:read("*a"))
		f:close()
	end
	return true, data
end

return utils
