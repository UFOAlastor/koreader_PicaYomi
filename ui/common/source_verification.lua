-- The source owns its form and session. The dialog owns its raster, input and
-- any in-flight replacement until submission, cancellation or page close.
local UI = require("ui/uimanager")
local Async = require("network.async_task")
local V = {}

local function isChallenge(err)
    return type(err) == "table" and err.code == "verification_required"
end

local function render(challenge, width, height)
    local w, h = require("util.image_size").from_data(challenge.image)
    local scale = math.min(require("device").screen:getWidth()/180, width/w, height/h)
    local image = require("ui/renderimage"):renderImageData(challenge.image, #challenge.image, false,
        math.max(1, math.floor(w*scale)), math.max(1, math.floor(h*scale)))
    if not image then error("验证码图片无法显示，请重试") end
    local widget = require("ui/widget/imagewidget"):new{image=image}
    -- Adopt the buffer now so closing before the next paint also frees it.
    widget:getSize()
    return widget
end

function V.prompt(source, challenge, retry, operation)
    Async.releaseIdleWorker()
    local screen = require("device").screen
    local width = math.floor(screen:getWidth()*.70)
    local original = render(challenge, width, math.floor(screen:getHeight()*.18))
    local height = math.max(original:getSize().h, screen:scaleBySize(32))
    local content = require("ui/widget/container/centercontainer"):new{
        dimen=require("ui/geometry"):new{w=width, h=height}, original,
    }
    local slot = require("ui/widget/container/framecontainer"):new{
        padding=0, margin=0, bordersize=0, content,
    }
    local signal, done, refreshing = {}, false, false
    local dialog, answer, resolved, refresh_task
    local function stopRefresh()
        if refresh_task then
            refresh_task.nonblocking = true
            refresh_task:cancel()
            refresh_task = nil
        end
    end
    local function finish(value, result)
        if done then return end
        done, answer, resolved = true, value, result
        UI:close(dialog, "ui")
        if signal._on_done then signal._on_done() end
    end
    local function replace(widget)
        content[1]:free()
        content[1] = widget
        UI:setDirty(dialog, "ui", slot.dimen)
    end
    local function status(text)
        replace(require("ui/widget/textwidget"):new{
            text=text, face=require("ui/font"):getFace("infofont"), max_width=width,
        })
    end
    local function failed()
        if done then return end
        refresh_task, refreshing = nil, false
        status("换图失败，请点「换一张」重试")
    end
    local function refresh()
        if done or refreshing then return end
        refreshing, challenge = true, nil
        status("正在换图…")
        local task = Async.run(function()
            local ok, data, err = operation({verification={refresh=true}})
            if done then return end
            if ok then
                refresh_task = nil
                finish(nil, {data=data})
            elseif isChallenge(err) then
                local widget = render(err, width, height)
                replace(widget)
                challenge, refreshing, refresh_task = err, false, nil
            else
                failed()
            end
        end, {on_error=failed, nonblocking_on_error=true})
        if not task.done then refresh_task = task end
    end
    dialog = require("ui.common.action_style").InputDialog:new{
        title=(source.name or source.identifier).." · 图片验证",
        description=retry and "验证尚未通过，请核对图片后再输入" or nil,
        input_hint="输入图片中的字符", is_picayomi_page=true,
        buttons={{
            {id="close", text="取消", callback=function() finish(nil) end},
            {text="换一张", callback=refresh},
            {text="提交", callback=function()
                if done or not challenge then return end
                local text = dialog:getInputText():match("^%s*(.-)%s*$")
                if #text>0 and #text<=128 and (not challenge.length or #text==challenge.length) then
                    finish({id=challenge.id, answer=text})
                end
            end},
        }},
    }
    local close = dialog.onCloseWidget
    dialog.onCloseWidget = function(self, ...)
        stopRefresh()
        close(self, ...)
        if not done then
            done = true
            if signal._on_done then signal._on_done() end
        end
    end
    dialog:addWidget(slot, false, true)
    local resumeNotice = require("ui.common.loading_task").pauseNotice()
    UI:show(dialog, "ui")
    dialog:onShowKeyboard()
    coroutine.yield({join={signal}, ready=function() return done end,
        on_cleanup=function() if not done then finish(nil) end end})
    if (answer or resolved) and resumeNotice then resumeNotice() end
    return answer, resolved
end

function V.run(source, operation, silent)
    local context
    while true do
        local ok, data, err = operation(context)
        if ok or silent or not isChallenge(err) then return ok, data, err end
        local reply, resolved = V.prompt(source, err, context~=nil, operation)
        if resolved then return true, resolved.data end
        if not reply then return false, nil, {code="cancelled", message="已取消验证"} end
        context = {verification=reply}
    end
end
-- Only a public, known origin and numeric work id are encoded. Never put
-- cookies, query text or a server-supplied redirect in the QR code.
function V.showWebsite(source,id)
    if not source or source.identifier~="bilinovel" then return end
    local url="https://www.bilinovel.net/"
    if id and tostring(id):match("^%d+$") and #tostring(id)<=32 then
        url=url.."novel/"..tostring(id)..".html"
    end
    return require("ui.common.qr_info").show{
        url=url,title_text="哔哩轻小说 · 原站",
        hint="扫码在浏览器查看 · 验证不会同步到阅读器",
    }
end
return V
