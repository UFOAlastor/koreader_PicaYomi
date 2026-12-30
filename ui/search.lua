local InputDialog = require("ui.common.action_style").InputDialog
local InfoMessage = require("ui.common.result_notice")
local Menu = require("ui.common.action_style").Menu
local Screen = require("device").screen
local UIManager = require("ui/uimanager")
local LoadingTask = require("ui.common.loading_task")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ButtonDialog = require("ui.common.action_style").ButtonDialog
local ConfirmBox = require("ui.common.action_style").ConfirmBox
local _ = require("gettext")
local T = require("ffi/util").template
local FavoriteActions = require("util.favorites")
local logger = require("util.logger")
local TextWidget = require("ui/widget/textwidget")
local CenterContainer = require("ui/widget/container/centercontainer")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local VerticalGroup = require("ui/widget/verticalgroup")
local Geom = require("ui/geometry")
local Font = require("ui/font")
local VisualComicList = require("ui.common.visual_comic_list")
local ComicDetail = require("ui.common.comic_detail")
local TapGuard = require("ui.common.tap_guard")
local SearchHistory = require("util.search_history")
local MenuStyle = require("ui.common.menu_style")
local MenuSwipe = require("ui.common.menu_swipe")
local WidgetSweep = require("util.widget_sweep")

local Search = WidgetContainer:extend{
    name = "picayomi_search",
    title = _("搜索"),
    width = Screen:getWidth(),
    height = Screen:getHeight(),
}

function Search:init()
    -- 初始化API和模型
    self.comic_api = require("api.comic")
    self.comic_model = require("model.comic")

    -- 初始化其他UI模块
    self.reader = require("ui.reader")

    -- 初始化搜索结果数据
    self.search_results = nil
    self.current_page = 1
    self.total_pages = 1
    self.total_count = nil
    self:ensureSourceSort(require("source.picayomi_registry"):getCurrent())
    self.current_keyword = ""
end

-- A reused page may outlive a source switch or updated sort declarations.
function Search:ensureSourceSort(source)
    local options=source and source.getSortOptions and source:getSortOptions("search") or {}
    local valid=false
    if self._sort_source==source then
        for _,option in ipairs(options)do
            if option.value==self.current_sort then valid=true;break end
        end
    end
    if not valid then self.current_sort=options[1] and options[1].value or nil end
    self._sort_source=source
end

function Search:show(return_callback)
    -- 保存返回回调
    self.return_callback = return_callback or function()
        -- 默认返回：关闭当前界面（会回到KOReader）
        if logger.enabled then logger.info("Search", "使用默认返回回调") end
    end

    -- 确保在显示前先保存实例
    self.instance = self
    -- 显示搜索输入框
    self:showSearchDialog()
end

-- The dialog is owned by one explicit entry. Action callbacks cannot close a
-- newer input, and closing it never implicitly reopens another input.
function Search:closeSearchDialog(expected)
    if expected and self.search_dialog~=expected then return false end
    local dialog=self.search_dialog
    self.search_dialog=nil
    if dialog then
        dialog._search_action_close=true
        dialog.close_callback=nil
        pcall(function()dialog:onCloseKeyboard()end)
        if WidgetSweep.isInStack(dialog)then UIManager:close(dialog,"ui")end
    end
    return true
end

function Search:showSearchDialog(input)
    self.source=require("source.picayomi_registry"):getCurrent()
    self:ensureSourceSort(self.source)
    self:closeSearchDialog()
    self._left=false
    self._dialog_generation=(self._dialog_generation or 0)+1
    local generation=self._dialog_generation
    local dialog
    dialog=InputDialog:new{
        is_picayomi_page=true,
        title=self.source and self.source.content_type=="novel" and _("搜索小说")or _("搜索漫画"),
        input=input or "",
        buttons={{
            {text=self.search_all and "当前源"or "✓ 当前源",callback=function()
                if self.search_dialog~=dialog then return end
                self.search_all=false;self:showSearchDialog(dialog:getInputText())
            end},
            {text=self.search_all and "✓ 全部源"or "全部源",callback=function()
                if self.search_dialog~=dialog then return end
                self.search_all=true;self:showSearchDialog(dialog:getInputText())
            end},
        },{
            {text=_("搜索"),callback=function()
                if self.search_dialog~=dialog then return end
                local input=dialog:getInputText():gsub("^%s+",""):gsub("%s+$","")
                self:closeSearchDialog(dialog)
                if input==""then
                    UIManager:show(InfoMessage:new{text=_("请输入搜索关键词")},"ui")
                    return
                end
                self.current_keyword=input;self.current_page=1
                self:performSearch()
            end},
            {text=_("历史"),enabled=SearchHistory.count()>0,callback=function()
                if not self:closeSearchDialog(dialog)then return end
                self:showHistoryMenu()
            end},
            {text=_("取消"),callback=function()
                if not self:closeSearchDialog(dialog)then return end
                self:leave()
            end},
        }},
    }
    local close=dialog.onCloseWidget
    dialog.onCloseWidget=function(widget,...)
        local owned=self.search_dialog==widget
        if owned then self.search_dialog=nil end
        close(widget,...)
        if owned and not widget.sweeping and not widget._search_action_close then
            -- The host is still removing this window. Return after that removal
            -- so Home cannot try to close the same dialog a second time.
            UIManager:nextTick(function()
                if self._dialog_generation==generation and not self.search_dialog and not self._left then self:leave()end
            end)
        end
    end
    self.search_dialog=dialog
    UIManager:show(dialog,"ui")
end

--- Every submitted/closed search returns to its caller, without a new input.
function Search:leave()
    if self._left then return end
    return require("ui.common.loading_task").withNotice(nil, Search._leaveNow, self)
end

function Search:_leaveNow()
    if self._left then return end
    self._left=true
    self._query_generation=(self._query_generation or 0)+1
    if self.search_task then self.search_task:cancel();self.search_task=nil end
    if self.aggregate_batch then self.aggregate_batch:cancel();self.aggregate_batch=nil end
    self:closeSearchDialog()
    for _,name in ipairs({"empty_dialog","history_delete_dialog","history_menu","result_menu"})do
        local widget=self[name];self[name]=nil
        if widget and WidgetSweep.isInStack(widget)then UIManager:close(widget,"ui")end
    end
    self.aggregate_results=nil
    self.skip_source=nil
    if self.return_callback then self.return_callback()end
end

--- 用历史里的一个关键词直接重搜
function Search:searchFromHistory(keyword, mode)
    if mode then self.search_all = mode == "all" end
    self.current_keyword = keyword
    self.current_page = 1
    self:performSearch()
end

--- 搜索历史列表 (全屏 Menu)
--
-- 流程: 释放输入框 -> 显示整屏菜单 -> 关闭时返回调用方。
-- 选中条目时不能再触发"关菜单"的收尾 (否则栈里会多压一个一模一样的搜索框,
-- 用户按「返回」要按好几次才退得出去) —— 由 MenuStyle.disableSelectAutoClose 统一拦住。
function Search:showHistoryMenu(page)
    return require("ui.common.loading_task").withNotice(require("gettext")("加载搜索历史…"), Search._showHistoryMenuNow, self, page)
end

function Search:_showHistoryMenuNow(page)
    local old_menu = self.history_menu
    local items = SearchHistory.entries()
    if #items == 0 then
        if old_menu then
            self.history_menu = nil
            if WidgetSweep.isInStack(old_menu) then UIManager:close(old_menu, "ui") end
        end
        -- 兜底: 「历史」按钮在无历史时是禁用态, 正常走不到这里
        self:leave()
        UIManager:show(InfoMessage:new{ text = _("还没有搜索历史") }, "ui")
        return
    end

    -- **item_table 必须在 Menu:new 之前建好**。Menu:init 的结尾会立刻调一次
    -- `updateItems(1, true)` (menu.lua:979) 把当时的 item_table 渲染成控件;
    -- 构造完再往 `menu.item_table` 里 table.insert, 控件早已生成完毕 ——
    -- 新条目不会出现在屏幕上, 页脚停在 "无项目" (用户报的正是这个)。
    -- 其余菜单 (分类 / 排行榜 / 漫画源 / 章节列表) 都是"先建表再 new"。
    local item_table = {}
    local menu
    for _i, entry in ipairs(items) do
        local keyword, mode = entry.keyword, entry.mode
        table.insert(item_table, {
            text = mode=="all" and T(_("%1（全部源）"), keyword) or keyword,
            search_keyword = keyword,
            search_mode = mode,
            picayomi_underline = true,
            callback = function()
                if self.history_menu~=menu or not WidgetSweep.isInStack(menu)then return end
                UIManager:close(menu, "ui")
                self.history_menu = nil
                self:searchFromHistory(keyword, mode)
            end,
        })
    end
    local clear_history = {
        text = _("清空历史"),
        callback = function()
            if self.history_menu ~= menu or not WidgetSweep.isInStack(menu) then return end
            UIManager:show(ConfirmBox:new{
                is_picayomi_page = true,
                text = _("确定清空全部搜索记录吗？清空后无法恢复。"),
                ok_text = _("清空"), cancel_text = _("取消"),
                ok_callback = function()
                    if self.history_menu ~= menu or not WidgetSweep.isInStack(menu) then return end
                    SearchHistory.clear()
                    UIManager:close(self.history_menu, "ui")
                    self.history_menu = nil
                    UIManager:show(InfoMessage:new{
                        text = _("已清空搜索历史"),
                        timeout = 1,
                    }, "ui")
                    self:leave()
                end,
            }, "ui")
        end,
    }
    -- 「返回」: 去掉右上角 ✕ 之后, 这里必须有一个看得见的退出口
    table.insert(item_table, {
        text = _("返回"),
        callback = function()
            if self.history_menu~=menu or not WidgetSweep.isInStack(menu)then return end
            UIManager:close(self.history_menu, "ui")
            self.history_menu = nil
            self:leave()
        end,
    })

    local title_bar = MenuStyle.titleBar{ title = _("搜索历史") }
    menu = Menu:new{
        footer_actions = {clear_history},
        is_picayomi_page = true, -- 退出 Picayomi 时由 util/widget_sweep 清扫
        title = title_bar.title,
        custom_title_bar = title_bar,
        item_table = item_table,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        full_width = true,
        -- 整屏菜单必须显式声明 (Menu 类默认 is_popout=true 会画圆角, 四角穿透)
        is_popout = false,
        covers_fullscreen = true,
        onMenuHold = function(_, item)
            if self.history_menu~=menu then return true end
            if item and item.search_keyword then
                self:confirmRemoveHistoryKeyword(item.search_keyword, item.search_mode)
            end
            return true
        end,
        close_callback = function()
            -- 返回键与可见返回入口都离开搜索，不重建输入框。
            if self.history_menu==menu then self:leave()end
        end,
    }
    self.history_menu=menu
    MenuStyle.disableSelectAutoClose(menu)
    TapGuard.install(self.history_menu)
    -- 左右滑动: 与其它全屏菜单一致 (左滑下一页 / 右滑上一页 / 第一页右滑 = 返回)
    -- 返回动作与条目里的「返回」相同: 收掉菜单 -> 返回调用方。
    MenuSwipe.attach(self.history_menu, function()
        if self.history_menu ~= menu or not WidgetSweep.isInStack(menu) then return end
        UIManager:close(menu, "ui")
        self.history_menu = nil
        self:leave()
    end)

    if page and page > 1 then
        self.history_menu:onGotoPage(math.min(page, self.history_menu.page_num))
    end
    WidgetSweep.replace_page(old_menu, self.history_menu)
end

function Search:confirmRemoveHistoryKeyword(keyword, mode)
    local menu = self.history_menu
    if not menu or not WidgetSweep.isInStack(menu) then return end
    if self.history_delete_dialog and WidgetSweep.isInStack(self.history_delete_dialog) then return end
    local dialog
    dialog = ConfirmBox:new{
        is_picayomi_page = true,
        text = T(_("确定删除搜索记录【%1】吗？"), keyword),
        ok_text = _("删除"),
        cancel_text = _("取消"),
        cancel_callback = function()
            if self.history_delete_dialog == dialog then self.history_delete_dialog = nil end
        end,
        ok_callback = function()
            if self.history_delete_dialog ~= dialog or not WidgetSweep.isInStack(dialog) then return end
            self.history_delete_dialog = nil
            -- A confirmation owned by an earlier page must not act after navigation.
            if self.history_menu ~= menu or not WidgetSweep.isInStack(menu) then return end
            local ok, err = SearchHistory.remove(keyword, mode)
            if not ok then
                UIManager:show(InfoMessage:new{
                    text = T(_("删除失败：%1"), require("ui.common.error_message").describe(err)),
                }, "ui")
                return
            end
            self:showHistoryMenu(menu.page)
        end,
    }
    self.history_delete_dialog = dialog
    UIManager:show(dialog, "ui")
end

function Search:performSearch()
    self:closeSearchDialog()
    local keyword=SearchHistory.normalize(self.current_keyword)
    if not keyword then
        UIManager:show(InfoMessage:new{text=_("请输入搜索关键词")},"ui")
        return
    end
    self.current_keyword=keyword
    -- Save the user's attempt before access checks or asynchronous HTTP. A
    -- failed, cancelled or empty response must never decide history retention.
    local saved,save_error=SearchHistory.add(keyword, self.search_all and "all" or "current")
    if not saved then
        UIManager:show(InfoMessage:new{text=T(_("搜索历史保存失败：%1"),save_error)},"ui")
    end
    local source=require("source.picayomi_registry"):getCurrent()
    self:ensureSourceSort(source)
    if self.search_all then self:performAggregateSearch(false);return end
    if not require("ui.common.source_access").check(source,"search")then return end
    self._left=false
    self._query_generation=(self._query_generation or 0)+1
    local generation=self._query_generation
    if self.search_task then self.search_task:cancel()end
    local function current()
        return not self._left and self._query_generation==generation
            and require("source.picayomi_registry"):getCurrent()==source
    end
    local loading=require("ui/widget/infomessage"):new{text=T(_("搜索【%1】…（点击取消）"),keyword)}
    UIManager:show(loading,"ui");UIManager:forceRePaint()
    local page,sort=self.current_page,self.current_sort
    self.search_task=LoadingTask.background(loading,function()
        if not current()then LoadingTask.close(loading);return end
        local success,data,err=LoadingTask.call(loading,function()
            return require("ui.common.source_verification").run(source,function(context)
                return self.comic_api:searchComics(keyword,page,sort,context)
            end)
        end)
        if not current()then return end
        if success and data then
            self.search_results=data.comics;self.current_page=data.page
            self.total_pages=data.pages;self.server_page_size=data.page_size
            self.result_has_more=data.has_more;self.total_count=data.total
            self:showSearchResults()
        else
            if type(err)=="table" and err.code=="cancelled" then return end
            local reason=require("ui.common.error_message").describe(err)
            if reason:find("浏览器验证",1,true) and source.identifier=="bilinovel" then
                self:showAlternatives(reason,true)
            elseif reason:find("浏览器验证",1,true) then
                UIManager:show(ConfirmBox:new{
                    text=reason.."\n".._("要用同一关键词搜索全部源吗？"),
                    ok_text=_("搜索全部源"),cancel_text=_("关闭"),
                    ok_callback=function()
                        if not current() then return end
                        self.search_all=true
                        self.skip_source=source
                        self.current_page=1
                        self:performSearch()
                    end,
                },"ui")
            else
                UIManager:show(InfoMessage:new{text=T(_("搜索失败: %1"),reason)},"ui")
            end
        end
    end,{
        is_cancelled=function()return not current()end,
        on_cancel=function()
            if self._query_generation==generation then self._query_generation=generation+1 end
        end,
        on_error=function(err)
            if current()then UIManager:show(InfoMessage:new{
                text=T(_("搜索失败: %1"),require("ui.common.error_message").describe(err))},"ui")end
        end,
    })
end

--- 当前源声明的搜索排序选项 (空表 -> 界面不显示排序按钮)
function Search:_sortOptions()
    local source = require("source.picayomi_registry"):getCurrent()
    if not (source and source.getSortOptions) then return {} end
    return source:getSortOptions("search") or {}
end

function Search:showAlternatives(reason,blocked)
    local source=require("source.picayomi_registry"):getCurrent()
    local generation,keyword=self._query_generation,self.current_keyword
    local dialog
    local function choose(fn)
        return function()
            if self._left or self._query_generation~=generation or self.empty_dialog~=dialog
                or not WidgetSweep.isInStack(dialog) then return end
            self.empty_dialog=nil
            UIManager:close(dialog,"ui")
            if require("source.picayomi_registry"):getCurrent()==source then fn() end
        end
    end
    local rows={
        {{text=_("修改关键词"),callback=choose(function() self:showSearchDialog(keyword) end)}},
        {{text=blocked and _("搜索其他源") or _("搜索全部源"),callback=choose(function()
            self.search_all=true
            self.skip_source=blocked and source or nil
            self.current_page=1
            self:performSearch()
        end)}},
    }
    if blocked then
        rows[#rows+1]={{text=_("原站二维码"),callback=choose(function()
            require("ui.common.source_verification").showWebsite(source)
        end)}}
    end
    rows[#rows+1]={{text=_("关闭"),callback=choose(function()self:leave()end)}}
    dialog=ButtonDialog:new{is_picayomi_page=true,title=reason,text=reason,buttons=rows}
    -- A swipe should navigate, never drag the choice box across the screen.
    dialog.movable.ges_events={}
    dialog.is_popout=true
    dialog.dimen=Screen:getSize()
    MenuSwipe.attach(dialog,rows[#rows][1].callback)
    self.empty_dialog=dialog
    UIManager:show(dialog,"ui")
end

function Search:showSearchResults()
    if self.search_all then return self:showAggregateResults()end
    self.source = require("source.picayomi_registry"):getCurrent()
    -- 换排序 / 重搜时旧列表要收掉, 否则窗口栈里会堆出多层一模一样的列表
    -- (踩过: "点了没反应" 就是这种堆叠造成的)。
    -- 但**不能先关再建**: 建新列表要排版, 中间露出来的是搜索框 (上一页) ——
    -- 真机上就是"点了排序先退回搜索页再刷新"。收在 replace_page 里 (先 show 新的)。
    local old_list = self.result_menu
    self.result_menu = nil

    if not self.search_results or #self.search_results == 0 then
        -- 没有结果: 旧列表必须收掉 (否则关掉提示又回到一份过期的结果)
        if old_list then UIManager:close(old_list, "ui") end
        self:showAlternatives(T(self.source and self.source.content_type=="novel" and _("没有找到与【%1】相关的小说") or _("没有找到与【%1】相关的漫画"), self.current_keyword))
        return
    end

    local comics = {}
    for _idx, comic in ipairs(self.search_results) do
        table.insert(comics, self.comic_model:processComicData(comic))
    end

    local source=require("source.picayomi_registry"):getCurrent()
    local function fetch(page,silent)
        return require("ui.common.source_verification").run(source,function(context)
            return self.comic_api:searchComics(self.current_keyword, page, self.current_sort,context)
        end,silent)
    end

    self.result_menu = VisualComicList:new{
        title = T(_("搜索结果: %1"), self.current_keyword),
        source = source,
        comics = comics,
        -- 单层分页: 翻到缓冲区末尾时由列表自己按需补货
        server_page = self.current_page,
        total_pages = self.total_pages, server_page_size = self.server_page_size,
        has_more = self.result_has_more,
        -- 首次进入就要有总条数, 否则界面算不出总屏数
        total_count = self.total_count,
        fetch_page = fetch,
        processor = function(raw) return self.comic_model:processComicData(raw) end,
        -- 搜索结果同样支持排序: 换排序 = 按新排序重搜第一页
        sort_options = self:_sortOptions(),
        sort = self.current_sort,
        on_sort_change = function(value)
            self.current_sort = value
            self.current_page = 1
            self:performSearch()
        end,
        on_select = function(comic, navigation)
            self:showComicDetail(comic, navigation)
        end,
        on_back = function(list)
            if list then UIManager:close(list, "ui") end
            self.result_menu = nil
            -- 搜索已经提交, 输入框在点「搜索」时就被释放了 —— 这里**不能**再
            -- showSearchDialog: 那会把已经释放的输入框重新压在主页上
            -- (真机 2026-10-18: "从结果列表返回, 搜索框还显示在主页上")。
            self:leave()
        end,
    }

    WidgetSweep.replace_page(old_list, self.result_menu)
end

function Search:showComicDetail(comic, navigation)
    if logger.enabled then logger.info("Picayomi", "显示漫画详情: " .. comic.title) end
    self.navigating_to_detail = true
    local generation = self._query_generation

    -- **不销毁结果列表** —— 详情页盖在它上面, 返回时原样露出来, 页码与已加载的
    -- 缓冲都在。以前这里 close + 置 nil, 返回时只能重新 showSearchResults():
    -- 一次网络请求 + 一个全新的 VisualComicList (screen_index = 1) —— 用户报的
    -- "进详情再返回, 列表又从第一页开始"。与 ui/home.lua / ui/history.lua 一致。
    -- (结果列表压在搜索输入框之上, 输入框在搜索发起时已关闭, 见 showSearchDialog 的
    --  调用点 —— 所以这里露出来的就是结果列表本身。)
    local registry=require("source.picayomi_registry")
    local sid=comic.source_id or navigation and navigation.source_id
    local source=sid and registry:get(sid) or navigation and navigation.source or registry:getCurrent()
    if sid and (not source or source.identifier~=sid or source._offline)then
        UIManager:show(InfoMessage:new{text="作品来源已不可用，请重新搜索。"},"ui")
        return
    end
    self.detail_menu = ComicDetail:new{
        navigation = navigation,
        comic = comic,
        source = source,
        source_id = source and source.identifier or "picacg",
        comic_model = self.comic_model,
        reader = self.reader,
        -- 登录走账号, 未登录走本地兜底 (规则统一在 util/favorites.buildAction)
        favorite_action = FavoriteActions.buildAction{
            source = source,
            source_id = source and source.identifier or "picacg",
            comic_api = self.comic_api,
            comic = comic,
        },
        on_back = function()
            if self._left or self._query_generation ~= generation then return end
            self.navigating_to_detail = false
            self.detail_menu = nil
            -- 列表还在窗口栈里就什么都不用做 (关掉详情页它自己就露出来了);
            -- 真的不在 (理论上不该发生) 才退回重建, 免得用户对着空屏。
            if not WidgetSweep.isInStack(self.result_menu) then
                self:showSearchResults()
            end
        end,
        on_return_from_reader = function()
            if self._left or self._query_generation ~= generation then return end
            -- 读完一话回来: 详情页**没有被关掉** (api/comic.lua 现在故意留着它,
            -- 它就是返回目标), 结果列表还在它下面 —— 什么都不用做, 栈顶就是详情页。
            -- 保留 self.detail_menu 引用 (页面还活着, 置 nil 是自欺)。
            self.navigating_to_detail = false
            if not WidgetSweep.isInStack(self.result_menu)
               and not WidgetSweep.isInStack(self.detail_menu) then
                self:leave()
            end
        end,
    }

    UIManager:show(self.detail_menu, "ui")
end


function Search:performAggregateSearch(retry,target)
    local Registry=require("source.picayomi_registry")
    local Service=require("util.aggregate_search")
    local Async=require("network.async_task")
    local source=Registry:getCurrent()
    local previous=retry and self.aggregate_batch or nil
    if self.search_task then self.search_task:cancel()end
    if self.aggregate_batch then self.aggregate_batch:cancel()end
    self._left=false
    self._query_generation=(self._query_generation or 0)+1
    local generation=self._query_generation
    local function current()return not self._left and self._query_generation==generation and Registry:getCurrent()==source end
    local sources=previous and previous.sources or Service.sources(Registry,source)
    if not previous and self.skip_source then
        local filtered={}
        for _,s in ipairs(sources) do if s~=self.skip_source then filtered[#filtered+1]=s end end
        sources=filtered
        self.skip_source=nil
    end
    local batch=Service.new(sources,self.current_keyword,previous,target)
    self.aggregate_batch=batch;self.aggregate_source=source
    local loading=require("ui.common.loading_progress"):new{
        title="搜索："..self.current_keyword,covers_fullscreen=not self.result_menu,progress={message="正在搜索",completed=0,total=#sources},
    }
    UIManager:show(loading,"ui");UIManager:forceRePaint()
    self.search_task=LoadingTask.background(loading,function()
        if not current()then LoadingTask.close(loading);return end
        local replies, fetched = {}, {}
        if previous then
            for _,entry in ipairs(sources) do
                local state=previous.states[entry.identifier]
                if state and state.challenge and batch.states[entry.identifier].status=="queued" then
                    local function refresh(context)
                        local ok, data, err = entry:search(batch.keyword, state.page, nil, nil, context)
                        if not ok and type(err)=="table" and err.code=="verification_required" then
                            state.challenge = err
                        end
                        return ok, data, err
                    end
                    local reply, result = require("ui.common.source_verification").prompt(entry, state.challenge, false, refresh)
                    if not reply and not result then LoadingTask.close(loading);self.aggregate_batch=previous;return end
                    replies[entry]=reply
                    fetched[entry]=result
                end
            end
        end
        batch:start{verification=replies,fetched=fetched,on_progress=function(p)
            if current()and not loading.closed then
                if p.count>0 and p.finished<p.total then
                    loading.on_preview=function()
                        if current() and not loading.closed then batch:keepResults() end
                    end
                else loading.on_preview=nil end
                loading:update{message=string.format("已找到 %d 项 · 已查来源",p.count),completed=p.finished,total=p.total}
            end
        end,admit=function()
            local snapshot=require("util.memory_guard").instance():snapshot()
            return not snapshot.available or snapshot.available>snapshot.reserve
        end}
        batch:await()
        if not current()then batch:cancel();LoadingTask.close(loading);return end
        loading.on_preview=nil
        loading:update{message="正在整理结果"}
        local items=require("util.search_rank").rank(batch.items,self.current_keyword,source and source.identifier,function()Async.wait(.001)end)
        if not current()then LoadingTask.close(loading);return end
        self.aggregate_results=items
        LoadingTask.close(loading)
        self:showAggregateResults()
    end,{
        delay=.01,is_cancelled=function()return not current()end,
        on_cancel=function()
            batch:cancel()
            if self._query_generation==generation then
                self._query_generation=generation+1
                self.aggregate_batch=previous
                if not self.result_menu then self:leave()end
            end
        end,
        on_error=function(err)
            batch:cancel()
            if current()then UIManager:show(InfoMessage:new{text=require("ui.common.error_message").describe(err)},"ui")end
        end,
    })
end

function Search:showAggregateResults()
    if self._left or not self.aggregate_batch then return end
    local old=self.result_menu
    local comics={}
    for _,item in ipairs(self.aggregate_results or {})do
        local comic=self.comic_model:processComicData(item)
        comic.source_id=item.source_id;comic.source_text=item.source_text;comic.content_type=item.content_type
        comics[#comics+1]=comic
    end
    local s=self.aggregate_batch:summary()
    local result
    result=require("ui.aggregate_search"):new{
        title=string.format("全部源：%s · %d/%d 源成功",self.current_keyword,s.complete,s.total),
        comics=comics,source=self.aggregate_source,batch=self.aggregate_batch,
        retry_search=function(target)
            if self._left or self.result_menu~=result then return end
            self:performAggregateSearch(true,target)
        end,
        on_select=function(comic,navigation)self:showComicDetail(comic,navigation)end,
        on_back=function()self:leave()end,
    }
    self.result_menu=result
    WidgetSweep.replace_page(old,self.result_menu)
end


return Search
