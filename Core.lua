local ADDON, ns = ...
local ITEMS, GUIDES, ORDER = ns.ITEMS, ns.GUIDES, ns.ORDER

local floor, ceil, max, min = math.floor, math.ceil, math.max, math.min
local tinsert, tsort, format = table.insert, table.sort, string.format

ForeverProfGuideDB = ForeverProfGuideDB or {}
local db

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
local function Money(copper)
    if not copper then return "|cff888888no data|r" end
    copper = floor(copper + 0.5)
    if GetCoinTextureString then return GetCoinTextureString(copper) end
    local g, s, c = floor(copper / 10000), floor(copper / 100) % 100, copper % 100
    return format("%dg %ds %dc", g, s, c)
end

local function ItemName(id)
    local info = ITEMS[id]
    return info and info.name or ("item:" .. id)
end

-- Current skill in a profession. Returns rank, maxRank (0, 0 if not learned).
local function GetSkill(prof)
    if GetProfessions and GetProfessionInfo then
        local p = { GetProfessions() }
        for i = 1, 6 do
            if p[i] then
                local name, _, rank, maxRank = GetProfessionInfo(p[i])
                if name == prof then return rank or 0, maxRank or 0 end
            end
        end
    end
    if GetNumSkillLines and GetSkillLineInfo then
        for i = 1, GetNumSkillLines() do
            local name, isHeader, _, rank, _, _, maxRank = GetSkillLineInfo(i)
            if not isHeader and name == prof then return rank or 0, maxRank or 0 end
        end
    end
    return 0, 0
end

---------------------------------------------------------------------------
-- Auctioneer pricing
---------------------------------------------------------------------------
local function AucReady()
    return AucAdvanced and AucAdvanced.API and AucAdvanced.API.QueryImage and AucAdvanced.Const
end

-- Sorted list of { unitPrice, count } buyouts from the latest Auctioneer scan.
local function GetListings(id)
    if not AucReady() then return nil end
    local C = AucAdvanced.Const
    local ok, rows = pcall(AucAdvanced.API.QueryImage, { itemId = id })
    if not ok or type(rows) ~= "table" then return nil end
    local list = {}
    for _, r in ipairs(rows) do
        local cnt, bo = r[C.COUNT], r[C.BUYOUT]
        if cnt and bo and cnt > 0 and bo > 0 then
            list[#list + 1] = { bo / cnt, cnt }
        end
    end
    tsort(list, function(a, b) return a[1] < b[1] end)
    return list
end

local function MarketValue(id)
    if not (AucAdvanced and AucAdvanced.API and AucAdvanced.API.GetMarketValue) then return nil end
    local ok, v = pcall(AucAdvanced.API.GetMarketValue, id)
    if ok and type(v) == "number" and v > 0 then return v end
end

-- Cost to buy qty from the cheapest listings. Returns total, unitLow, listedCount, short.
-- short = how many had to be priced at market value because the AH ran out.
local function PriceFor(id, qty)
    if qty <= 0 then return 0, nil, 0, 0 end
    local list = GetListings(id)
    if list and #list > 0 then
        local total, left, listed = 0, qty, 0
        for _, l in ipairs(list) do listed = listed + l[2] end
        for _, l in ipairs(list) do
            local take = min(l[2], left)
            total = total + take * l[1]
            left = left - take
            if left == 0 then break end
        end
        if left > 0 then
            total = total + left * (MarketValue(id) or list[#list][1])
        end
        return total, list[1][1], listed, left
    end
    local mv = MarketValue(id)
    if mv then return mv * qty, mv, 0, qty end
    return nil, nil, 0, qty
end

---------------------------------------------------------------------------
-- Guide maths
---------------------------------------------------------------------------
-- Skill brackets you can tick per profession. With none ticked ("Auto")
-- the guide follows the bracket your skill is in.
local BRACKETS = {
    { key = "1-75",    lo = 1,   hi = 75 },
    { key = "75-150",  lo = 75,  hi = 150 },
    { key = "150-225", lo = 150, hi = 225 },
    { key = "225-300", lo = 225, hi = 300 },
}

local function CurrentBracket(skill)
    for i, b in ipairs(BRACKETS) do
        if skill < b.hi or i == #BRACKETS then return b end
    end
end

-- Ticked brackets for a profession as a set { ["75-150"] = true, ... }, or nil for Auto.
local function GetSelection(prof)
    local sel = db.bracket[prof]
    if type(sel) == "string" then -- saved by 1.2.0 (single bracket)
        if sel == "all" then sel = { ["1-75"] = true, ["75-150"] = true, ["150-225"] = true, ["225-300"] = true }
        elseif sel == "current" then sel = nil
        else sel = { [sel] = true } end
        db.bracket[prof] = sel
    end
    if type(sel) == "table" and next(sel) then return sel end
    return nil
end

-- Merged skill ranges { {lo, hi}, ... } and a label like "1-75 + 150-300".
local function GetRanges(prof, skill)
    local sel = GetSelection(prof)
    local ranges = {}
    for _, b in ipairs(BRACKETS) do
        if (sel and sel[b.key]) or (not sel and b == CurrentBracket(skill)) then
            local last = ranges[#ranges]
            if last and last[2] == b.lo then last[2] = b.hi else tinsert(ranges, { b.lo, b.hi }) end
        end
    end
    local parts = {}
    for _, r in ipairs(ranges) do tinsert(parts, r[1] .. "-" .. r[2]) end
    return ranges, table.concat(parts, " + ")
end

-- Fraction of a step still to do inside the ranges, from your skill up.
local function Remaining(step, skill, ranges)
    local overlap = 0
    for _, r in ipairs(ranges) do
        local o = min(step.to, r[2]) - max(step.from, skill, r[1])
        if o > 0 then overlap = overlap + o end
    end
    return overlap / (step.to - step.from)
end

-- The part of a step that falls inside the ranges, as "from-to" (nil if none).
local function ClipRange(step, ranges)
    local lo, hi
    for _, r in ipairs(ranges) do
        local a, b = max(step.from, r[1]), min(step.to, r[2])
        if b > a then lo, hi = min(lo or a, a), max(hi or b, b) end
    end
    return lo and format("%d-%d", lo, hi)
end

-- Crafts for a step: fixed crafts plus the cheapest of its choices (by live AH price).
-- Returns crafts, list of the names that lost. Cached per render.
local stepCache = {}
local function StepCrafts(step)
    local hit = stepCache[step]
    if hit then return hit[1], hit[2] end
    local crafts, losers = {}, {}
    for _, c in ipairs(step.crafts or {}) do tinsert(crafts, c) end
    if step.choices then
        local best, bestCost
        for _, option in ipairs(step.choices) do
            local cost = 0
            for _, c in ipairs(option) do
                for _, m in ipairs(c.mats) do
                    if not m[3] then
                        local p = PriceFor(m[1], m[2])
                        cost = cost + (p or 1e12)
                    end
                end
            end
            if not bestCost or cost < bestCost then best, bestCost = option, cost end
        end
        for _, option in ipairs(step.choices) do
            if option == best then
                for _, c in ipairs(option) do tinsert(crafts, c) end
            else
                for _, c in ipairs(option) do tinsert(losers, c[2]) end
            end
        end
    end
    stepCache[step] = { crafts, losers }
    return crafts, losers
end

local function BuildShopping(prof, skill, ranges)
    local need, order = {}, {}
    local function add(id, n)
        if not need[id] then need[id] = 0; tinsert(order, id) end
        need[id] = need[id] + n
    end
    for _, step in ipairs(GUIDES[prof].steps) do
        local frac = Remaining(step, skill, ranges)
        if frac > 0 then
            for _, craft in ipairs((StepCrafts(step))) do
                for _, m in ipairs(craft.mats) do
                    if not m[3] then add(m[1], ceil(m[2] * frac)) end
                end
            end
            if step.produces then add(step.produces[1], -ceil(step.produces[2] * frac)) end
        end
    end
    local rows = {}
    for _, id in ipairs(order) do
        if need[id] > 0 then
            local have = GetItemCount and GetItemCount(id, true) or 0
            local buy = max(0, need[id] - have)
            local cost, low, listed, short = PriceFor(id, buy)
            tinsert(rows, { id = id, need = need[id], have = have, buy = buy, cost = cost, low = low, listed = listed, short = short })
        end
    end
    return rows
end

---------------------------------------------------------------------------
-- UI
---------------------------------------------------------------------------
local frame, scroll, content, summary
local tabs, rowPool = {}, {}
local currentProf
local WIDTH, CONTENT_W = 720, 650

local ICONS = {
    Leatherworking = "Interface\\Icons\\Trade_LeatherWorking",
    Blacksmithing  = "Interface\\Icons\\Trade_BlackSmithing",
    Engineering    = "Interface\\Icons\\Trade_Engineering",
    Alchemy        = "Interface\\Icons\\Trade_Alchemy",
    Tailoring      = "Interface\\Icons\\Trade_Tailoring",
    Enchanting     = "Interface\\Icons\\Trade_Engraving",
    Cooking        = "Interface\\Icons\\INV_Misc_Food_15",
}

local COLS = { -- x, width, justify
    { 0, 280, "LEFT" }, { 290, 55, "RIGHT" }, { 350, 55, "RIGHT" }, { 410, 55, "RIGHT" }, { 470, 180, "RIGHT" },
}

local function GetRow(i)
    local row = rowPool[i]
    if not row then
        row = CreateFrame("Frame", nil, content)
        row:SetWidth(CONTENT_W)
        row.cols = {}
        for c, def in ipairs(COLS) do
            local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            fs:SetPoint("TOPLEFT", row, "TOPLEFT", def[1], 0)
            fs:SetWidth(def[2])
            fs:SetJustifyH(def[3])
            fs:SetWordWrap(false)
            row.cols[c] = fs
        end
        row.text = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        row.text:SetPoint("TOPLEFT")
        row.text:SetJustifyH("LEFT")
        row.text:SetWordWrap(true)
        rowPool[i] = row
    end
    return row
end

local layout = { n = 0, y = 0 }

local function Begin()
    layout.n, layout.y = 0, 0
end

local function NextRow()
    layout.n = layout.n + 1
    local row = GetRow(layout.n)
    row:ClearAllPoints()
    row:SetPoint("TOPLEFT", content, "TOPLEFT", 0, -layout.y)
    row:Show()
    return row
end

-- A wrapping line of text. indent in pixels, font object optional.
local function Line(text, indent, font, gap)
    local row = NextRow()
    for _, fs in ipairs(row.cols) do fs:Hide() end
    row.text:Show()
    row.text:SetFontObject(font or "GameFontHighlightSmall")
    row.text:ClearAllPoints()
    row.text:SetPoint("TOPLEFT", row, "TOPLEFT", indent or 0, 0)
    row.text:SetWidth(CONTENT_W - (indent or 0))
    row.text:SetText(text)
    local h = row.text:GetStringHeight() + (gap or 3)
    row:SetHeight(h)
    layout.y = layout.y + h
end

local function Columns(values, font)
    local row = NextRow()
    row.text:Hide()
    for c, fs in ipairs(row.cols) do
        fs:Show()
        fs:SetFontObject(font or "GameFontHighlightSmall")
        fs:SetText(values[c] or "")
    end
    row:SetHeight(15)
    layout.y = layout.y + 15
end

local function Spacer(h)
    layout.y = layout.y + (h or 8)
end

local function Finish()
    for i = layout.n + 1, #rowPool do rowPool[i]:Hide() end
    content:SetHeight(max(layout.y, 1))
end

local function MatsText(mats, frac)
    local parts = {}
    for _, m in ipairs(mats) do
        local q = ceil(m[2] * frac)
        local name = ItemName(m[1])
        if m[3] then name = "|cffaaaaff" .. name .. "|r" end
        tinsert(parts, q .. " " .. name)
    end
    return table.concat(parts, ", ")
end

local function Render()
    if not frame or not frame:IsShown() then return end
    local prof = currentProf
    local guide = GUIDES[prof]
    local skill, maxRank = GetSkill(prof)

    for i, t in ipairs(tabs) do
        if t.prof == prof and PanelTemplates_SetTab then PanelTemplates_SetTab(frame, i) end
    end
    if frame.headerIcon then frame.headerIcon:SetTexture(ICONS[prof]) end
    if frame.title then frame.title:SetText(prof .. " Guide  |cff8f877a1-300|r") end
    wipe(stepCache)

    local ranges, bracketLabel = GetRanges(prof, skill)
    local sel = GetSelection(prof)
    for _, cb in ipairs(frame.bracketChecks or {}) do
        if cb.key == "auto" then
            cb:SetChecked(sel == nil)
            cb.text:SetText("Auto |cff8f877a(" .. CurrentBracket(skill).key .. ")|r")
        else
            cb:SetChecked(sel ~= nil and sel[cb.key] == true)
        end
    end

    local rows = BuildShopping(prof, skill, ranges)
    local total, missing = 0, false
    for _, r in ipairs(rows) do
        if r.cost then total = total + r.cost elseif r.buy > 0 then missing = true end
    end

    local skillText = maxRank > 0 and format("%d / %d", skill, maxRank) or "|cffff5555not learned|r"
    local src = AucReady() and "|cff55ff55Auctioneer live|r" or "|cffff5555Auctioneer not loaded|r"
    summary:SetText(format("Skill: |cffffffff%s|r     Cost %s: %s%s     %s",
        skillText, bracketLabel, Money(total), missing and " |cffff5555+?|r" or "", src))

    Begin()

    -- Shopping list
    Line(format("|cffffd100Shopping List %s|r  |cff888888(what's left of this bracket from your skill, minus bags + bank)|r", bracketLabel), 0, "GameFontNormal", 5)
    if #rows == 0 then
        Line("|cff55ff55Nothing left to buy for " .. bracketLabel .. ".|r")
    else
        Columns({ "|cffffd100Item|r", "|cffffd100Need|r", "|cffffd100Have|r", "|cffffd100Buy|r", "|cffffd100Cost (cheapest)|r" })
        for _, r in ipairs(rows) do
            local info = ITEMS[r.id] or {}
            local name = ItemName(r.id) .. (info.vendor and " |cff888888(vendor)|r" or "")
            local haveCol = r.have >= r.need and ("|cff55ff55" .. r.have .. "|r") or tostring(r.have)
            local cost
            if r.buy == 0 then
                cost = "|cff55ff55-|r"
            else
                cost = Money(r.cost)
                if r.short and r.short > 0 and r.cost then cost = "|cffff9933*|r" .. cost end
            end
            Columns({ name, tostring(r.need), haveCol, r.buy > 0 and tostring(r.buy) or "|cff55ff550|r", cost })
        end
        Spacer(4)
        Columns({ "|cffffd100Total|r", "", "", "", Money(total) })
        Line("|cff888888Cost walks up the cheapest buyouts in your last Auctioneer scan. |cffff9933*|r|cff888888 = not enough listed, rest priced at market value. Vendor items are usually cheaper from the vendor.|r", 0, nil, 2)
    end

    -- Steps
    Spacer(10)
    Line("|cffffd100Craft Steps|r", 0, "GameFontNormal", 5)
    for _, step in ipairs(guide.steps) do
      local range = ClipRange(step, ranges)
      if range then
        local frac = Remaining(step, skill, ranges)
        local shown = frac > 0 and frac or Remaining(step, 0, ranges)
        local current = frac > 0 and skill >= step.from
        local crafts, losers = StepCrafts(step)
        for i, craft in ipairs(crafts) do
            local prefix
            if i > 1 then
                prefix = "            + "
            elseif frac == 0 then
                prefix = "|cff666666" .. range .. "|r  "
            elseif current then
                prefix = "|cff55ff55> " .. range .. "|r  "
            else
                prefix = "|cffffffff" .. range .. "|r  "
            end
            local count = ceil(craft[1] * shown)
            local body = format("%dx %s  |cffbbbbbb(%s)|r", count, craft[2], MatsText(craft.mats, shown))
            if frac == 0 then body = "|cff666666" .. body:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "") .. "|r" end
            if current and i == 1 then body = body .. "  |cff55ff55<- you are here|r" end
            Line(prefix .. body, 0, nil, 1)
        end
        if #losers > 0 and frac > 0 then
            Line("|cff88aaccCheapest on your AH. Other option: " .. table.concat(losers, ", ") .. "|r", 46, nil, 1)
        end
        if step.note and frac > 0 then
            Line("|cffaaaaaa" .. step.note .. "|r", 46, nil, 4)
        else
            Spacer(3)
        end
      end
    end
    Line("|cff888888Blue items are intermediates you craft earlier in the guide.|r", 0, nil, 2)

    -- Tips
    Spacer(10)
    Line("|cffffd100Trainers & Tips|r", 0, "GameFontNormal", 5)
    for _, tip in ipairs(guide.tips) do Line("- " .. tip, 0, nil, 4) end

    Finish()
end

local function SelectProf(prof)
    currentProf = prof
    db.prof = prof
    if scroll then scroll:SetVerticalScroll(0) end
    Render()
end

-- Forever theme, same colours and borders as LFG Inbox / ForeverLFG
local THEME = {
    backing = { 0.025, 0.022, 0.018, 0.97 },
    inset   = { 0, 0, 0, 0.55 },
    border  = { 0.70, 0.56, 0.22, 1 },
    divider = { 0.55, 0.39, 0.12, 1 },
}
local WINDOW_BACKDROP = {
    bgFile = "Interface\\Buttons\\WHITE8X8",
    edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
    edgeSize = 24,
    insets = { left = 5, right = 5, top = 5, bottom = 5 },
}
local INSET_BACKDROP = {
    bgFile = "Interface\\Buttons\\WHITE8X8",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
    edgeSize = 12,
    insets = { left = 3, right = 3, top = 3, bottom = 3 },
}

local function CreateTab(i)
    local name = "ForeverProfGuideFrameTab" .. i
    for _, template in ipairs({ "CharacterFrameTabButtonTemplate", "PanelTabButtonTemplate" }) do
        local ok, tab = pcall(CreateFrame, "Button", name, frame, template)
        if ok and tab then return tab end
    end
end

local function CreateUI()
    frame = CreateFrame("Frame", "ForeverProfGuideFrame", UIParent, "BackdropTemplate")
    frame:SetBackdrop(WINDOW_BACKDROP)
    frame:SetBackdropColor(unpack(THEME.backing))
    frame:SetSize(WIDTH, 600)
    frame:SetFrameStrata("HIGH")
    frame:SetToplevel(true)
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", frame.StartMoving)
    frame:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local p, _, rp, x, y = self:GetPoint()
        db.pos = { p, rp, x, y }
    end)
    frame:SetClampedToScreen(true)
    if db.pos then
        frame:SetPoint(db.pos[1], UIParent, db.pos[2], db.pos[3], db.pos[4])
    else
        frame:SetPoint("CENTER")
    end
    tinsert(UISpecialFrames, "ForeverProfGuideFrame")

    -- Header: profession icon, gold title, status line, refresh + close
    local icon = frame:CreateTexture(nil, "ARTWORK")
    icon:SetSize(26, 26)
    icon:SetPoint("TOPLEFT", 16, -13)
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    frame.headerIcon = icon
    local iconBorder = CreateFrame("Frame", nil, frame, "BackdropTemplate")
    iconBorder:SetPoint("TOPLEFT", icon, -3, 3)
    iconBorder:SetPoint("BOTTOMRIGHT", icon, 3, -3)
    iconBorder:SetBackdrop({ edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 10 })
    iconBorder:SetBackdropBorderColor(unpack(THEME.border))

    frame.title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    frame.title:SetPoint("LEFT", icon, "RIGHT", 10, 6)

    summary = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    summary:SetPoint("TOPLEFT", frame.title, "BOTTOMLEFT", 0, -2)
    summary:SetJustifyH("LEFT")

    local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -5, -5)

    local refresh = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
    refresh:SetSize(64, 22)
    refresh:SetPoint("RIGHT", close, "LEFT", -2, 0)
    refresh:SetText("Refresh")
    refresh:SetScript("OnClick", Render)
    summary:SetPoint("RIGHT", refresh, "LEFT", -8, 0)
    summary:SetWordWrap(false)

    local divider = frame:CreateTexture(nil, "BORDER")
    divider:SetColorTexture(unpack(THEME.divider))
    divider:SetHeight(1)
    divider:SetPoint("TOPLEFT", 14, -48)
    divider:SetPoint("TOPRIGHT", -14, -48)

    -- Content panel
    local panel = CreateFrame("Frame", nil, frame, "BackdropTemplate")
    panel:SetBackdrop(INSET_BACKDROP)
    panel:SetBackdropColor(unpack(THEME.inset))
    panel:SetBackdropBorderColor(unpack(THEME.border))
    panel:SetPoint("TOPLEFT", 14, -84)

    -- Bracket selector, saved per profession
    local bracketLabel = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    bracketLabel:SetPoint("TOPLEFT", 18, -62)
    bracketLabel:SetText("BRACKET")
    frame.bracketChecks = {}
    local prevB = bracketLabel
    local entries = { { key = "auto" } }
    for _, b in ipairs(BRACKETS) do tinsert(entries, { key = b.key }) end
    for _, e in ipairs(entries) do
        local cb = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate")
        cb:SetSize(24, 24)
        cb:SetPoint("LEFT", prevB, "RIGHT", prevB == bracketLabel and 6 or 8, prevB == bracketLabel and 0 or -1)
        cb.key = e.key
        cb.text = cb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        cb.text:SetPoint("LEFT", cb, "RIGHT", 0, 1)
        cb.text:SetText(e.key == "auto" and "Auto" or e.key)
        cb:SetHitRectInsets(0, -60, 0, 0)
        cb:SetScript("OnClick", function(self)
            if e.key == "auto" then
                db.bracket[currentProf] = nil
            else
                local sel = GetSelection(currentProf) or {}
                sel[e.key] = self:GetChecked() and true or nil
                db.bracket[currentProf] = next(sel) and sel or nil
            end
            if scroll then scroll:SetVerticalScroll(0) end
            Render()
        end)
        cb:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            if e.key == "auto" then
                GameTooltip:AddLine("Auto")
                GameTooltip:AddLine("Follow your skill: shows the bracket you're in now. Ticking any bracket turns this off.", 1, 1, 1, true)
            else
                GameTooltip:AddLine("Skill " .. e.key)
                GameTooltip:AddLine("Tick as many brackets as you like - the shopping list and steps cover all of them. Remembered per profession.", 1, 1, 1, true)
            end
            GameTooltip:Show()
        end)
        cb:SetScript("OnLeave", function() GameTooltip:Hide() end)
        tinsert(frame.bracketChecks, cb)
        prevB = cb.text
    end
    panel:SetPoint("BOTTOMRIGHT", -14, 14)

    scroll = CreateFrame("ScrollFrame", "ForeverProfGuideScroll", panel, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", 8, -8)
    scroll:SetPoint("BOTTOMRIGHT", -28, 8)
    content = CreateFrame("Frame", nil, scroll)
    content:SetSize(CONTENT_W, 1)
    scroll:SetScrollChild(content)

    -- Profession tabs along the bottom edge, like the Character frame
    local prev
    for i, prof in ipairs(ORDER) do
        local tab = CreateTab(i)
        if tab then
            tab:SetID(i)
            tab:SetText(prof)
            tab.prof = prof
            if PanelTemplates_TabResize then pcall(PanelTemplates_TabResize, tab, 0) end
            if prev then
                tab:SetPoint("LEFT", prev, "RIGHT", -15, 0)
            else
                tab:SetPoint("TOPLEFT", frame, "BOTTOMLEFT", 12, 4)
            end
            tab:SetScript("OnClick", function()
                PlaySound(SOUNDKIT and SOUNDKIT.IG_CHARACTER_INFO_TAB or 841)
                SelectProf(prof)
            end)
            tabs[#tabs + 1] = tab
            prev = tab
        end
    end
    frame.Tabs = tabs
    if PanelTemplates_SetNumTabs then PanelTemplates_SetNumTabs(frame, #tabs) end

    frame:SetScript("OnShow", function()
        if SOUNDKIT and SOUNDKIT.IG_MAINMENU_OPEN then PlaySound(SOUNDKIT.IG_MAINMENU_OPEN) end
        Render()
    end)
    frame:SetScript("OnHide", function()
        if SOUNDKIT and SOUNDKIT.IG_MAINMENU_CLOSE then PlaySound(SOUNDKIT.IG_MAINMENU_CLOSE) end
    end)
    frame:Hide()
end

local function Toggle(prof)
    if not frame then CreateUI() end
    if prof then currentProf = prof end
    if frame:IsShown() and not prof then frame:Hide() return end
    frame:Show()
    SelectProf(currentProf)
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local pending = false
local function QueueRender()
    if pending or not frame or not frame:IsShown() then return end
    pending = true
    C_Timer.After(0.5, function() pending = false; Render() end)
end

local ev = CreateFrame("Frame")
ev:RegisterEvent("PLAYER_LOGIN")
ev:SetScript("OnEvent", function(self, event, arg1)
    if event == "PLAYER_LOGIN" then
        ForeverProfGuideDB = ForeverProfGuideDB or {}
        db = ForeverProfGuideDB
        db.bracket = db.bracket or {}
        currentProf = db.prof
        if not GUIDES[currentProf or ""] then
            currentProf = ORDER[1]
            for _, p in ipairs(ORDER) do
                if select(2, GetSkill(p)) > 0 then currentProf = p break end
            end
        end
        self:RegisterEvent("BAG_UPDATE")
        self:RegisterEvent("BANKFRAME_CLOSED")
        self:RegisterEvent("SKILL_LINES_CHANGED")
        self:RegisterEvent("AUCTION_HOUSE_CLOSED")
        self:RegisterEvent("TRADE_SKILL_SHOW")
    elseif event == "TRADE_SKILL_SHOW" then
        if frame and frame:IsShown() and GetTradeSkillLine then
            local name = GetTradeSkillLine()
            if GUIDES[name] and name ~= currentProf then SelectProf(name) return end
        end
        QueueRender()
    else
        QueueRender()
    end
end)

SLASH_FOREVERPROFGUIDE1 = "/fpg"
SLASH_FOREVERPROFGUIDE2 = "/profguide"
SlashCmdList.FOREVERPROFGUIDE = function(msg)
    msg = (msg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    local pick
    if msg ~= "" then
        for _, p in ipairs(ORDER) do
            if p:lower():sub(1, #msg) == msg then pick = p break end
        end
    end
    Toggle(pick)
end
