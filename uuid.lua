--[[
 * UUID生成模块
 * 简化版本：生成符合RFC4122的UUID
--]]

local random = math.random

-- 生成十六进制字符
local function hex(len)
    local result = ""
    for i = 1, len do
        local digit = random(0, 15)
        result = result .. string.format("%x", digit)
    end
    return result
end

-- 生成随机UUID
local function generate()
    -- 格式: xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx
    -- 其中y是8,9,a,b中的一个
    local uuid = hex(8) .. "-" .. hex(4) .. "-4" .. hex(3) .. "-"

    -- 生成y (8,9,a,b中的一个)
    local y = {"8", "9", "a", "b"}
    uuid = uuid .. y[random(1, 4)] .. hex(3) .. "-" .. hex(12)

    return uuid
end

-- 导出接口
return function()
    return generate()
end