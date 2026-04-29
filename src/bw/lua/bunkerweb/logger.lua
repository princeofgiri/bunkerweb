local class = require "middleclass"
local errlog = require "ngx.errlog"
local logger = class("logger")

local upper = string.upper
local raw_log = errlog.raw_log

local loggers = {}

function logger:initialize(prefix)
	self.prefix = upper(prefix)
end

local logger_new = logger.new
function logger:new(prefix)
	if loggers[prefix] then
		return loggers[prefix]
	end
	local obj = logger_new(self, prefix)
	loggers[prefix] = obj
	return obj
end

local get_sys_filter_level = errlog.get_sys_filter_level

function logger:log(level, msg)
	if level > get_sys_filter_level() then
		return
	end
	raw_log(level, "[" .. self.prefix .. "] " .. msg)
end

return logger
