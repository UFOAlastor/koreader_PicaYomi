local sha2 = require("ffi/sha2")
local md5 = sha2.md5
local logger = require("util.logger")
local basexx = require("basexx")
local Crypto = {}

-- 生成随机UUID
function Crypto:generateUUID()
    -- 生成UUID v4格式
    local template = "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx"
    return string.gsub(template, "[xy]", function(c)
        local v = c == "x" and math.random(0, 0xf) or math.random(8, 0xb)
        return string.format("%x", v)
    end)
end

-- 生成随机nonce
function Crypto:generateNonce()
    return (self:generateUUID():gsub("-", ""))
end

function Crypto:hmacSha256(key, data)
    return sha2.hmac(sha2.sha256, key, data)
end

-- MD5加密
function Crypto:md5(str)
    return md5(str)
end

-- Base64编码
function Crypto:base64Encode(data)
    return basexx.to_base64(data)
end

-- Base64解码
function Crypto:base64Decode(data)
    return basexx.from_base64(data)
end

-- 生成API签名
function Crypto:generateSignature(method, path, time, nonce)
    if logger.enabled then logger.info("Picayomi Crypto: 生成API签名: 方法=" .. method .. ", 路径=" .. path) end

    -- 处理路径，确保不以/开头（与参考代码实现一致）
    if path:sub(1, 1) == "/" then
        path = path:sub(2) -- 去掉开头的斜杠
    end

    -- API密钥
    local api_key = "C69BAF41DA5ABD1FFEDC6D2FEA56B"

    -- 组合待签名字符串（与test_login.py完全一致）
    local str = path .. time .. nonce .. string.lower(method) .. api_key

    -- 转为小写
    str = string.lower(str)

    if logger.enabled then logger.info("Picayomi Crypto: 待签名数据长度: " .. #str) end

    -- HMAC密钥（与test_login.py完全一致）
    local hmac_key = "~d}$Q7$eIni=V)9\\RK/P.RM4;9[7|@/CA}b~OW!3?EV`:<>M7pddUBL5n|0/*Cn"

    return self:hmacSha256(hmac_key, str)
end

-- 密码加密方法
function Crypto:encryptPassword(password)
    if logger.enabled then logger.info("Picayomi Crypto: 对密码进行加密") end

    if not password or password == "" then
        logger.warn("Picayomi Crypto: 尝试加密空密码")
        return ""
    end

    -- 使用MD5加密密码
    local md5_result = self:md5(password)
    local encrypted = ""

    -- 转换为十六进制字符串
    if type(md5_result) == "string" then
        -- 如果返回的是原始字节字符串，转换为十六进制
        encrypted = ""
        for i = 1, #md5_result do
            encrypted = encrypted .. string.format("%02x", string.byte(md5_result, i))
        end
    else
        -- 如果是其他格式，使用统一的转换方法
        encrypted = basexx.to_hex(md5_result)
    end

    if logger.enabled then logger.info("Picayomi Crypto: 密码加密完成") end
    return encrypted
end

-- 诊断SSL错误
function Crypto:diagnoseSSLError(error_message)
    if logger.enabled then logger.dbg("Picayomi Crypto: 诊断SSL错误: " .. tostring(error_message)) end

    local diagnostic_result = ""

    -- 简单的结果，不再详细记录
    if logger.enabled then logger.dbg("Picayomi Crypto: SSL错误诊断结果: " .. diagnostic_result) end

    return diagnostic_result
end

return Crypto