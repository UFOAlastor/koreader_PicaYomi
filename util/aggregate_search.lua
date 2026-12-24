-- Independent per-source requests, one batch deadline, durable partial results.
-- UI and HTTP lifecycle are supplied by the existing cooperative task system.
local M={REQUEST_TIMEOUT=15,BATCH_TIMEOUT=45,PAGE_DELAY=5.1,CONCURRENCY=2}
local Caps=require("source.capabilities")
local last_request=setmetatable({},{__mode="k"})
function M.sources(registry,current)
    local out={};local kind=current and current.content_type or "comic"
    for _,entry in ipairs(registry:list())do
        local source=registry:get(entry.identifier)
        if source and not source._offline and (source.content_type or "comic")==kind
            and ((source.capabilities or {}).search or source.hasCapability and source:hasCapability("search"))then
            out[#out+1]=source
        end
    end
    return out
end
function M.new(sources,keyword,previous,target)
    local self={keyword=keyword,states={},items={},seen={}}
    for _,source in ipairs(sources)do
        local old=previous and previous.states[source.identifier]
        local same=old and old.source==source
        local state={source=source,status=same and old.status=="complete"and "complete"or "queued",
            page=same and old.page or 1,count=same and old.count or 0,pages_seen={}}
        if same then
            for key,value in pairs(old.pages_seen or {})do state.pages_seen[key]=value end
            if old.status=="failed" and (target and source~=target or not target and (old.browser or old.login)) then
                state.status,state.error,state.login,state.browser,state.challenge="failed",old.error,old.login,old.browser,old.challenge
            end
        end
        self.states[source.identifier]=state
    end
    if previous then
        for _,item in ipairs(previous.items)do
            self.items[#self.items+1]=item;self.seen[item.source_id.."\0"..tostring(item._id)]=true
        end
    end
    self.sources=sources
    return setmetatable(self,{__index=M})
end
function M:summary()
    local finished,complete,failed,login,browser=0,0,0,0,0
    for _,source in ipairs(self.sources)do
        local state=self.states[source.identifier]
        if state.status=="complete"then complete=complete+1;finished=finished+1
        elseif state.status=="failed"then
            failed=failed+1;finished=finished+1
            if state.login then login=login+1 elseif state.browser then browser=browser+1 end
        end
    end
    return {finished=finished,total=#self.sources,complete=complete,failed=failed,count=#self.items,login=login,browser=browser,retryable=failed-login-browser}
end
function M:wake()
    local signal=self.signal;self.signal=nil
    if signal and signal._on_done then signal._on_done()end
end
function M:await()
    if not self.active then return end
    local signal={};self.signal=signal
    coroutine.yield({join={signal},ready=function()return not self.active end})
end
function M:keepResults()
    if not self.active or #self.items==0 then return end
    for _,state in pairs(self.states) do
        if state.status~="complete" and state.status~="failed" then
            state.status="failed"
            state.error="已暂停，可继续搜索"
        end
    end
    self:cancel()
end
function M:cancel()
    self.active=false
    if self._stop then self._stop();self._stop=nil end
    self:wake()
end
function M:start(opts)
    opts=opts or {}
    local UI=opts.ui or require("ui/uimanager")
    local Async=opts.async or require("network.async_task")
    local clock=opts.clock or require("socket").gettime
    self.active=true;self.tasks={};self.timers={};self.running=0
    local deadline=clock()+(opts.batch_timeout or M.BATCH_TIMEOUT)
    local pump,finish
    -- Each timer owns one host callback, even across many pages.
    local function timer(fn)
        local function fire()
            if not self.timers[fire] then return end
            self.timers[fire]=nil
            fn()
        end
        return fire
    end
    local function schedule(delay,callback)
        if self.active and not self.timers[callback] then
            self.timers[callback]=true
            UI:scheduleIn(delay,callback)
        end
    end
    local pump_timer=timer(function() pump() end)
    local page_timers={}
    local function wait_page(state,delay)
        state.status="waiting"
        if not page_timers[state] then
            page_timers[state]=timer(function()
                state.status="queued"
                pump()
            end)
        end
        schedule(delay,page_timers[state])
    end
    local function progress()if opts.on_progress then opts.on_progress(self:summary())end end
    local function stop_tasks()
        for fn in pairs(self.timers)do UI:unschedule(fn)end;self.timers={}
        for _,state in pairs(self.states)do
            local task=state.task;state.task=nil
            if task then task.nonblocking=true;task:cancel()end
        end
    end
    self._stop=stop_tasks
    finish=function(timeout)
        if not self.active then return end
        self.active=false
        if timeout then for _,state in pairs(self.states)do
            if state.status~="complete"and state.status~="failed"then state.status="failed";state.error="搜索超时，已保留取得的结果"end
        end end
        stop_tasks();self._stop=nil;progress();self:wake()
        if opts.on_done then opts.on_done(self)end
    end
    local function failed(state,err)
        if not self.active or state.status~="running"then return end
        state.task=nil;state.status="failed"
        state.error=require("ui.common.error_message").describe(err)
        self.running=self.running-1;progress();schedule(0,pump_timer)
    end
    local function receive(state,data)
        assert(type(data)=="table"and type(data.comics)=="table","搜索结果格式错误")
        local added=0
        for _,raw in ipairs(data.comics)do
            assert(type(raw)=="table"and raw._id~=nil and type(raw.title)=="string","搜索条目格式错误")
            state.count=state.count+1
            local key=state.source.identifier.."\0"..tostring(raw._id)
            if not self.seen[key]then
                local item={};for k,v in pairs(raw)do item[k]=v end
                item.source_id=state.source.identifier;item.source_text=state.source.name or item.source_id
                item.content_type=state.source.content_type or "comic";item.search_rank=state.count
                self.items[#self.items+1]=item;self.seen[key]=true;added=added+1
            end
        end
        local more=data.has_more
        if more==nil and tonumber(data.pages)then more=state.page<tonumber(data.pages)end
        if more==nil then
            if #data.comics==0 then more=false else error("无法确认搜索是否完整，已保留取得的结果")end
        end
        -- Detect repeated pages within this attempt, independently of retained retry items.
        local ids={};for _,item in ipairs(data.comics)do ids[#ids+1]=tostring(item._id)end
        table.sort(ids);local signature=table.concat(ids,"\0")
        state.pages_seen=state.pages_seen or {}
        if more and (#ids==0 or state.pages_seen[signature])then error("搜索续页重复，已保留取得的结果")end
        state.pages_seen[signature]=true
        return more
    end
    pump=function()
        if not self.active then return end
        if clock()>=deadline then finish(true);return end
        for _,source in ipairs(self.sources)do
            if not self.active or self.running>=(opts.concurrency or M.CONCURRENCY)then break end
            local state=self.states[source.identifier]
            if state.status=="queued"and last_request[source] then
                local remaining=(opts.page_delay or M.PAGE_DELAY)-(clock()-last_request[source])
                if remaining>0 then
                    wait_page(state,remaining)
                end
            end
            if state.status=="queued"then
                state.status="running";self.running=self.running+1
                local task=Async.run(function()
                    if Caps.needsLogin(source,"search")then
                        state.login=true
                        failed(state,"请先登录")
                        return
                    end
                    if opts.admit and not opts.admit()then error("可用内存不足，已保留取得的结果")end
                    last_request[source]=clock()
                    local reply=opts.verification and opts.verification[source]
                    if reply then opts.verification[source]=nil end
                    local ok, data, err
                    local fetched = opts.fetched and opts.fetched[source]
                    if fetched then
                        ok, data = true, fetched.data
                        opts.fetched[source] = nil
                    else
                        ok,data,err=source:search(self.keyword,state.page,nil,nil,reply and {verification=reply})
                    end
                    if not self.active or state.status~="running"then return end
                    if clock()>=deadline then finish(true);return end
                    if not ok and type(err)=="table" and err.code=="verification_required" then
                        state.challenge=err;failed(state,"该源需要输入图片验证码，请点击重试");return
                    end
                    if not ok then
                        local reason=require("ui.common.error_message").describe(err)
                        if reason:find("浏览器验证",1,true) then state.browser=true
                        elseif reason:find("登录",1,true) and (source.capabilities or {}).login then state.login=true end
                        failed(state,reason)
                        return
                    end
                    local more=receive(state,data)
                    state.task=nil;self.running=self.running-1
                    if more then
                        state.page=state.page+1
                        wait_page(state,opts.page_delay or M.PAGE_DELAY)
                    else state.status="complete"end
                    progress();schedule(0,pump_timer)
                end,{timeout=math.min(opts.request_timeout or M.REQUEST_TIMEOUT,deadline-clock()),
                    on_error=function(err)failed(state,err)end,
                    on_cancel=function()failed(state,"搜索已中断，请重试")end})
                task.nonblocking=true
                if state.status=="running"then state.task=task end
            end
        end
        if self:summary().finished==#self.sources then finish(false)end
    end
    schedule(opts.batch_timeout or M.BATCH_TIMEOUT,timer(function() finish(true) end))
    progress();schedule(0,pump_timer)
    return self
end
return M
