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
-- Item info (names, links, icons) and the auction house
---------------------------------------------------------------------------
local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

-- Item link, or nil if the game hasn't loaded the item yet (it asks for it,
-- and GET_ITEM_INFO_RECEIVED redraws the window when it arrives).
local function ItemLink(id)
    local _, link = GetInfo(id)
    if not link and C_Item and C_Item.RequestLoadItemDataByID then
        pcall(C_Item.RequestLoadItemDataByID, id)
    end
    return link
end

local function ItemIcon(id)
    local icon = (C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(id))
        or (GetItemIcon and GetItemIcon(id))
    return icon or 134400 -- question mark
end

-- Item name in its quality colour (white until the item has loaded)
local function ItemColorName(id)
    local link = ItemLink(id)
    local color = link and link:match("^(|c%x%x%x%x%x%x%x%x)")
    return (color or "|cffffffff") .. ItemName(id) .. "|r"
end

-- The open auction house window: AuctionHouseFrame (modern) or AuctionFrame (classic)
local function AHFrame()
    if AuctionHouseFrame and AuctionHouseFrame:IsShown() then return AuctionHouseFrame end
    if AuctionFrame and AuctionFrame:IsShown() then return AuctionFrame end
end

-- Search the open auction house for an item name. Must run from a click.
local function SearchAH(name)
    local ahFrame = AHFrame()
    if not ahFrame then return false end
    local ok = pcall(function()
        if ahFrame == AuctionHouseFrame then
            if AuctionHouseFrame.SetDisplayMode and AuctionHouseFrameDisplayMode then
                AuctionHouseFrame:SetDisplayMode(AuctionHouseFrameDisplayMode.Buy)
            end
            local bar = AuctionHouseFrame.SearchBar
            bar.SearchBox:SetText(name)
            if bar.StartSearch then bar:StartSearch() else bar.SearchButton:Click() end
        else
            if AuctionFrameTab1 and PanelTemplates_GetSelectedTab
                and PanelTemplates_GetSelectedTab(AuctionFrame) ~= 1 then
                AuctionFrameTab1:Click()
            end
            BrowseName:SetText(name)
            if BrowseSearchButton then BrowseSearchButton:Click() else AuctionFrameBrowse_Search() end
        end
    end)
    return ok
end

---------------------------------------------------------------------------
-- Look: flat dark panels, thin borders, one gold accent
---------------------------------------------------------------------------
local FONT = STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF"
local WHITE = "Interface\\Buttons\\WHITE8X8"
local C = {
    bg      = { 0.055, 0.055, 0.065, 0.97 },
    side    = { 0.085, 0.085, 0.095, 1 },
    border  = { 0.24, 0.24, 0.27, 1 },
    accent  = { 1.00, 0.78, 0.25 },
    text    = { 0.92, 0.92, 0.92 },
    dim     = { 0.56, 0.56, 0.60 },
}
local DIM, ACCENT, GOOD, WARN, BLUE, MATE = "|cff8f8f99", "|cffffc740", "|cff59d973", "|cffff9933", "|cff8fb8e0", "|cffaaaaff"
local CHECK = "|TInterface\\RaidFrame\\ReadyCheck-Ready:14|t"

local function Flat(f, bg, border)
    f:SetBackdrop({ bgFile = WHITE, edgeFile = WHITE, edgeSize = 1 })
    f:SetBackdropColor(bg[1], bg[2], bg[3], bg[4] or 1)
    local b = border or C.border
    f:SetBackdropBorderColor(b[1], b[2], b[3], b[4] or 1)
end

local function Fill(parent, layer, color)
    local t = parent:CreateTexture(nil, layer)
    t:SetColorTexture(color[1], color[2], color[3], color[4] or 1)
    return t
end

local function FS(parent, size, color)
    local fs = parent:CreateFontString(nil, "OVERLAY")
    fs:SetFont(FONT, size or 12, "")
    fs:SetShadowOffset(1, -1)
    fs:SetShadowColor(0, 0, 0, 0.9)
    local c = color or C.text
    fs:SetTextColor(c[1], c[2], c[3])
    return fs
end

-- A flat text button (used for close, refresh-style and footer buttons)
local function TextButton(parent, label, size)
    local b = CreateFrame("Button", nil, parent, "BackdropTemplate")
    Flat(b, { 1, 1, 1, 0.04 })
    b.label = FS(b, size or 11)
    b.label:SetPoint("CENTER")
    b.label:SetText(label)
    local hl = Fill(b, "HIGHLIGHT", { 1, 1, 1, 0.08 })
    hl:SetAllPoints()
    b:SetSize(b.label:GetStringWidth() + 20, 22)
    return b
end

-- A chip: a small toggle button that shows whether it's selected
local function MakeChip(parent)
    local b = CreateFrame("Button", nil, parent, "BackdropTemplate")
    Flat(b, { 1, 1, 1, 0.04 })
    b:SetHeight(22)
    b.label = FS(b, 11)
    b.label:SetPoint("CENTER")
    local hl = Fill(b, "HIGHLIGHT", { 1, 1, 1, 0.06 })
    hl:SetAllPoints()
    function b:SetSelected(on)
        if on then
            self:SetBackdropColor(C.accent[1], C.accent[2], C.accent[3], 0.18)
            self:SetBackdropBorderColor(C.accent[1], C.accent[2], C.accent[3], 1)
            self.label:SetTextColor(1, 0.9, 0.6)
        else
            self:SetBackdropColor(1, 1, 1, 0.04)
            self:SetBackdropBorderColor(C.border[1], C.border[2], C.border[3], 1)
            self.label:SetTextColor(C.text[1], C.text[2], C.text[3])
        end
    end
    function b:SetLabel(text)
        self.label:SetText(text)
        self:SetWidth(self.label:GetStringWidth() + 22)
    end
    return b
end

-- Scroll area with mouse-wheel scrolling and a thin scrollbar
local function MakeScroll(parent, width)
    local sf = CreateFrame("ScrollFrame", nil, parent)
    local content = CreateFrame("Frame", nil, sf)
    content:SetSize(width, 1)
    sf:SetScrollChild(content)
    local track = Fill(parent, "ARTWORK", { 1, 1, 1, 0.04 })
    track:SetWidth(4)
    track:SetPoint("TOPLEFT", sf, "TOPRIGHT", 6, 0)
    track:SetPoint("BOTTOMLEFT", sf, "BOTTOMRIGHT", 6, 0)
    local thumb = Fill(parent, "OVERLAY", { 1, 1, 1, 0.28 })
    thumb:SetWidth(4)
    local function UpdateThumb()
        local range, h = sf:GetVerticalScrollRange(), sf:GetHeight()
        if range <= 0 or h <= 0 then thumb:Hide(); track:Hide(); return end
        track:Show(); thumb:Show()
        local th = max(24, h * h / (h + range))
        thumb:SetHeight(th)
        thumb:ClearAllPoints()
        thumb:SetPoint("TOP", track, "TOP", 0, -((h - th) * sf:GetVerticalScroll() / range))
    end
    sf:EnableMouseWheel(true)
    sf:SetScript("OnMouseWheel", function(self, delta)
        local v = self:GetVerticalScroll() - delta * 48
        self:SetVerticalScroll(max(0, min(v, self:GetVerticalScrollRange())))
    end)
    sf:SetScript("OnVerticalScroll", UpdateThumb)
    sf:SetScript("OnScrollRangeChanged", UpdateThumb)
    sf:SetScript("OnSizeChanged", UpdateThumb)
    return sf, content
end

---------------------------------------------------------------------------
-- List building: widgets are pooled by kind and reused on every redraw
---------------------------------------------------------------------------
local function NewList(content, width, compact)
    return { content = content, width = width, compact = compact, y = 0, pools = {}, used = {} }
end

local function BeginList(L)
    L.y = 0
    wipe(L.used)
end

local function Take(L, kind, make)
    local pool = L.pools[kind]
    if not pool then pool = {}; L.pools[kind] = pool end
    local i = (L.used[kind] or 0) + 1
    L.used[kind] = i
    local w = pool[i]
    if not w then w = make(L.content, L.compact); pool[i] = w end
    w:ClearAllPoints()
    w:SetWidth(L.width)
    w:Show()
    return w
end

local function Place(L, w, h, gap)
    w:SetPoint("TOPLEFT", L.content, "TOPLEFT", 0, -L.y)
    w:SetHeight(h)
    L.y = L.y + h + (gap or 0)
end

local function EndList(L)
    for kind, pool in pairs(L.pools) do
        for i = (L.used[kind] or 0) + 1, #pool do pool[i]:Hide() end
    end
    L.content:SetHeight(max(L.y, 1))
end

-- Section heading with an optional note on the right and a hairline under it
local function MakeHeading(parent)
    local h = CreateFrame("Frame", nil, parent)
    h.title = FS(h, 14, C.accent)
    h.title:SetPoint("BOTTOMLEFT", 2, 6)
    h.note = FS(h, 11, C.dim)
    h.note:SetPoint("BOTTOMRIGHT", -4, 7)
    h.note:SetJustifyH("RIGHT")
    local line = Fill(h, "ARTWORK", C.border)
    line:SetHeight(1)
    line:SetPoint("BOTTOMLEFT")
    line:SetPoint("BOTTOMRIGHT")
    return h
end

local function Heading(L, title, note, topGap)
    L.y = L.y + (topGap or 0)
    local h = Take(L, "heading", MakeHeading)
    h.title:SetText(title)
    h.note:SetText(note or "")
    Place(L, h, 28, 4)
end

-- Wrapping text
local function MakeText(parent)
    local f = CreateFrame("Frame", nil, parent)
    f.fs = FS(f, 12)
    f.fs:SetPoint("TOPLEFT")
    f.fs:SetJustifyH("LEFT")
    f.fs:SetWordWrap(true)
    f.fs:SetSpacing(2)
    return f
end

local function Text(L, text, size, indent, gap)
    local f = Take(L, "text", MakeText)
    f.fs:SetFont(FONT, size or 12, "")
    f.fs:ClearAllPoints()
    f.fs:SetPoint("TOPLEFT", f, "TOPLEFT", indent or 4, 0)
    f.fs:SetWidth(L.width - (indent or 4) - 4)
    f.fs:SetText(text)
    Place(L, f, f.fs:GetStringHeight() + 2, gap or 4)
end

---------------------------------------------------------------------------
-- Shopping list rows (shared by the guide window and the auction house panel)
---------------------------------------------------------------------------
-- Columns, measured from the row's right edge: { right offset, width }
local SHOP_COLS = {
    full    = { cost = { -8, 120 }, buy = { -136, 50 }, have = { -192, 50 }, need = { -248, 50 }, nameRight = -306 },
    compact = { cost = { -6, 92 },  buy = { -104, 36 }, nameRight = -146 },
}

local function PlaceCol(fs, row, col)
    fs:SetWidth(col[2])
    fs:SetJustifyH("RIGHT")
    fs:SetPoint("RIGHT", row, "RIGHT", col[1], 0)
end

local function RowClick(self)
    local id = self.itemID
    if not id then return end
    if IsShiftKeyDown() or IsControlKeyDown() then
        -- Shift: link in chat, or into the AH search box. Ctrl: preview.
        local link = ItemLink(id)
        if link and HandleModifiedItemClick then HandleModifiedItemClick(link) end
        return
    end
    SearchAH(ItemName(id))
end

local function RowEnter(self)
    if not self.itemID then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetHyperlink("item:" .. self.itemID)
    GameTooltip:AddLine(" ")
    if AHFrame() then
        GameTooltip:AddLine("Click: search the auction house for it", 0.56, 0.72, 0.88)
    else
        GameTooltip:AddLine("Open the auction house, then click to search for it", 0.56, 0.72, 0.88)
    end
    GameTooltip:AddLine("Shift-click: link it in chat or the AH search box", 0.56, 0.72, 0.88)
    GameTooltip:Show()
end

local function MakeShopRow(parent, compact)
    local cols = compact and SHOP_COLS.compact or SHOP_COLS.full
    local r = CreateFrame("Button", nil, parent)
    r:RegisterForClicks("LeftButtonUp")
    r.bg = Fill(r, "BACKGROUND", { 1, 1, 1, 0 })
    r.bg:SetAllPoints()
    local hl = Fill(r, "HIGHLIGHT", { 1, 1, 1, 0.08 })
    hl:SetAllPoints()
    local size = compact and 18 or 20
    r.icon = r:CreateTexture(nil, "ARTWORK")
    r.icon:SetSize(size, size)
    r.icon:SetPoint("LEFT", 6, 0)
    r.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    r.name = FS(r, 12)
    r.name:SetPoint("LEFT", r.icon, "RIGHT", 8, 0)
    r.name:SetPoint("RIGHT", r, "RIGHT", cols.nameRight, 0)
    r.name:SetJustifyH("LEFT")
    r.name:SetWordWrap(false)
    r.cost = FS(r, 12); PlaceCol(r.cost, r, cols.cost)
    r.buy = FS(r, 12);  PlaceCol(r.buy, r, cols.buy)
    if cols.have then
        r.have = FS(r, 12); PlaceCol(r.have, r, cols.have)
        r.need = FS(r, 12, C.dim); PlaceCol(r.need, r, cols.need)
    end
    r:SetScript("OnClick", RowClick)
    r:SetScript("OnEnter", RowEnter)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    return r
end

local function MakeColHead(parent, compact)
    local cols = compact and SHOP_COLS.compact or SHOP_COLS.full
    local h = CreateFrame("Frame", nil, parent)
    h.item = FS(h, 11, C.dim)
    h.item:SetPoint("LEFT", compact and 32 or 34, 0)
    h.item:SetText("ITEM")
    h.cost = FS(h, 11, C.dim); PlaceCol(h.cost, h, cols.cost); h.cost:SetText("COST")
    h.buy = FS(h, 11, C.dim);  PlaceCol(h.buy, h, cols.buy);   h.buy:SetText("BUY")
    if cols.have then
        h.have = FS(h, 11, C.dim); PlaceCol(h.have, h, cols.have); h.have:SetText("HAVE")
        h.need = FS(h, 11, C.dim); PlaceCol(h.need, h, cols.need); h.need:SetText("NEED")
    end
    return h
end

local function MakeTotal(parent, compact)
    local cols = compact and SHOP_COLS.compact or SHOP_COLS.full
    local t = CreateFrame("Frame", nil, parent)
    local line = Fill(t, "ARTWORK", C.border)
    line:SetHeight(1)
    line:SetPoint("TOPLEFT")
    line:SetPoint("TOPRIGHT")
    t.label = FS(t, 12, C.accent)
    t.label:SetPoint("LEFT", compact and 32 or 34, -1)
    t.cost = FS(t, 13)
    t.cost:SetWidth(160)
    t.cost:SetJustifyH("RIGHT")
    t.cost:SetPoint("RIGHT", t, "RIGHT", cols.cost[1], -1)
    return t
end

-- Fills the shopping list into L. Returns nothing; uses S from Compute().
local function ShopList(L, S)
    if #S.rows == 0 then
        Text(L, GOOD .. "Nothing left to buy for " .. S.label .. ".|r", 12, 6, 6)
        return
    end
    Place(L, Take(L, "colhead", MakeColHead), 18, 2)
    for i, data in ipairs(S.rows) do
        local r = Take(L, "shop", MakeShopRow)
        local info = ITEMS[data.id] or {}
        local done = data.buy == 0
        r.itemID = data.id
        r.bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.035 or 0)
        r.icon:SetTexture(ItemIcon(data.id))
        r.name:SetText(ItemColorName(data.id) .. (info.vendor and (DIM .. "  vendor|r") or ""))
        if done then
            r.buy:SetText(CHECK)
            r.cost:SetText("")
        else
            r.buy:SetText(tostring(data.buy))
            local cost = Money(data.cost)
            if data.short and data.short > 0 and data.cost then cost = WARN .. "*|r " .. cost end
            r.cost:SetText(cost)
        end
        if r.have then
            r.need:SetText(tostring(data.need))
            r.have:SetText(data.have >= data.need and (GOOD .. data.have .. "|r") or tostring(data.have))
        end
        r:SetAlpha(done and 0.5 or 1)
        Place(L, r, L.compact and 24 or 26, 0)
    end
    local t = Take(L, "total", MakeTotal)
    t.label:SetText(S.left > 0 and "Total" or "All bought")
    t.cost:SetText(Money(S.total) .. (S.missing and (WARN .. " +?|r") or ""))
    Place(L, t, 28, 6)
end

---------------------------------------------------------------------------
-- Steps
---------------------------------------------------------------------------
local function MatsText(mats, frac)
    local parts = {}
    for _, m in ipairs(mats) do
        local q = ceil(m[2] * frac)
        local color = m[3] and MATE or DIM  -- intermediates you craft yourself are blue
        tinsert(parts, color .. q .. " " .. ItemName(m[1]) .. "|r")
    end
    return table.concat(parts, DIM .. ", |r")
end

local function MakeStep(parent)
    local r = CreateFrame("Frame", nil, parent)
    r.bg = Fill(r, "BACKGROUND", { 1, 1, 1, 0 })
    r.bg:SetAllPoints()
    r.bar = Fill(r, "ARTWORK", C.accent)
    r.bar:SetWidth(3)
    r.bar:SetPoint("TOPLEFT")
    r.bar:SetPoint("BOTTOMLEFT")
    r.pill = CreateFrame("Frame", nil, r, "BackdropTemplate")
    r.pill:SetSize(72, 20)
    r.pill:SetPoint("TOPLEFT", 10, -5)
    Flat(r.pill, { 1, 1, 1, 0.05 }, { 1, 1, 1, 0.12 })
    r.range = FS(r.pill, 11)
    r.range:SetPoint("CENTER")
    r.text = FS(r, 12)
    r.text:SetPoint("TOPLEFT", r.pill, "TOPRIGHT", 12, -3)
    r.text:SetJustifyH("LEFT")
    r.text:SetWordWrap(true)
    r.text:SetSpacing(3)
    return r
end

local function StepList(L, S)
    for _, step in ipairs(S.guide.steps) do
        local range = ClipRange(step, S.ranges)
        if range then
            local frac = Remaining(step, S.skill, S.ranges)
            local shown = frac > 0 and frac or Remaining(step, 0, S.ranges)
            local current = frac > 0 and S.skill >= step.from
            local crafts, losers = StepCrafts(step)
            for i, craft in ipairs(crafts) do
                local r = Take(L, "step", MakeStep)
                local first, last = i == 1, i == #crafts
                local count = ceil(craft[1] * shown)
                local text = format("|cffffffff%dx|r  %s", count, craft[2])
                if first and current then text = text .. "     " .. ACCENT .. "you are here|r" end
                text = text .. "\n" .. MatsText(craft.mats, shown)
                if last and frac > 0 and #losers > 0 then
                    text = text .. "\n" .. BLUE .. "Cheapest on your AH. Other option: " .. table.concat(losers, ", ") .. "|r"
                end
                if last and frac > 0 and step.note then
                    text = text .. "\n" .. DIM .. step.note .. "|r"
                end
                r.range:SetText(first and range or "+")
                r.text:SetWidth(L.width - 104)
                r.text:SetText(text)
                local isCurrent = current and first
                r.bar:SetShown(current)
                r.bg:SetColorTexture(C.accent[1], C.accent[2], C.accent[3], current and 0.06 or 0)
                if isCurrent then
                    r.pill:SetBackdropBorderColor(C.accent[1], C.accent[2], C.accent[3], 1)
                    r.range:SetTextColor(1, 0.9, 0.6)
                else
                    r.pill:SetBackdropBorderColor(1, 1, 1, 0.12)
                    r.range:SetTextColor(C.text[1], C.text[2], C.text[3])
                end
                r.pill:SetShown(first)
                r:SetAlpha(frac == 0 and 0.4 or 1)  -- steps you're past
                Place(L, r, max(30, r.text:GetStringHeight() + 12), last and 6 or 0)
            end
        end
    end
end

---------------------------------------------------------------------------
-- Working out what to show
---------------------------------------------------------------------------
local currentProf

local function Compute(prof)
    local S = { prof = prof, guide = GUIDES[prof] }
    S.skill, S.maxRank = GetSkill(prof)
    S.ranges, S.label = GetRanges(prof, S.skill)
    local rows = BuildShopping(prof, S.skill, S.ranges)
    S.total, S.missing, S.left = 0, false, 0
    local todo, done = {}, {}
    for _, r in ipairs(rows) do
        if r.cost then S.total = S.total + r.cost elseif r.buy > 0 then S.missing = true end
        if r.buy > 0 then S.left = S.left + 1; tinsert(todo, r) else tinsert(done, r) end
    end
    for _, r in ipairs(done) do tinsert(todo, r) end  -- things you already have go last
    S.rows = todo
    return S
end

---------------------------------------------------------------------------
-- The guide window
---------------------------------------------------------------------------
local frame, mainList, mainScroll
local ahPanel, ahList, ahScroll
local profButtons, chips = {}, {}
local W, H, HEADER, SIDEBAR = 800, 620, 64, 56
local LEFT = SIDEBAR + 16
local MAIN_W = W - LEFT - 26

local ICONS = {
    Leatherworking = "Interface\\Icons\\Trade_LeatherWorking",
    Blacksmithing  = "Interface\\Icons\\Trade_BlackSmithing",
    Engineering    = "Interface\\Icons\\Trade_Engineering",
    Alchemy        = "Interface\\Icons\\Trade_Alchemy",
    Tailoring      = "Interface\\Icons\\Trade_Tailoring",
    Enchanting     = "Interface\\Icons\\Trade_Engraving",
    Cooking        = "Interface\\Icons\\INV_Misc_Food_15",
}

local function RenderMain(S)
    local prof = S.prof
    frame.icon:SetTexture(ICONS[prof])
    frame.title:SetText(prof)

    -- Skill and progress bar
    if S.maxRank > 0 then
        frame.skill:SetText(format("Skill  |cffffffff%d|r / %d", S.skill, S.maxRank))
        frame.barFill:SetWidth(max(1, frame.barBg:GetWidth() * min(1, S.skill / 300)))
        frame.barFill:Show()
    else
        frame.skill:SetText("|cffff6659Not learned|r")
        frame.barFill:Hide()
    end

    -- Cost to finish the selected range
    frame.costLabel:SetText("TO BUY FOR " .. S.label)
    frame.cost:SetText(Money(S.total) .. (S.missing and (WARN .. " +?|r") or ""))
    frame.source:SetText(AucReady() and (GOOD .. "Auctioneer prices|r") or "|cffff6659Auctioneer not loaded|r")

    -- Sidebar
    for _, b in ipairs(profButtons) do
        local on = b.prof == prof
        local _, maxR = GetSkill(b.prof)
        b.mark:SetShown(on)
        b:SetBackdropBorderColor(on and C.accent[1] or C.border[1], on and C.accent[2] or C.border[2], on and C.accent[3] or C.border[3], 1)
        b.icon:SetDesaturated(not on and maxR == 0)
        b.icon:SetAlpha((on or maxR > 0) and 1 or 0.5)
    end

    -- Skill range chips
    local sel = GetSelection(prof)
    for _, chip in ipairs(chips) do
        if chip.key == "auto" then
            chip:SetLabel("Auto  " .. DIM .. CurrentBracket(S.skill).key .. "|r")
            chip:SetSelected(sel == nil)
        elseif chip.key == "ah" then
            chip:SetSelected(db.ahPanel)
        else
            chip:SetSelected(sel ~= nil and sel[chip.key] == true)
        end
    end

    local L = mainList
    BeginList(L)
    Heading(L, "Shopping list", "What's left of " .. S.label .. " from your skill, minus bags and bank")
    ShopList(L, S)
    if #S.rows > 0 then
        Text(L, DIM .. "Click an item while the auction house is open to search for it. Shift-click to link it. "
            .. "Cost walks up the cheapest buyouts in your last Auctioneer scan. " .. WARN .. "*|r" .. DIM
            .. " = not enough listed, the rest is priced at market value.|r", 11, 4, 4)
    end

    Heading(L, "Steps", MATE .. "Blue|r" .. DIM .. " = made earlier in the guide|r", 14)
    StepList(L, S)

    Heading(L, "Trainers and tips", nil, 14)
    for _, tip in ipairs(S.guide.tips) do Text(L, ACCENT .. "-|r  " .. tip, 12, 6, 6) end
    EndList(L)
end

---------------------------------------------------------------------------
-- The shopping list panel next to the auction house
---------------------------------------------------------------------------
local AH_W = 340

local function RenderAH(S)
    ahPanel.icon:SetTexture(ICONS[S.prof])
    ahPanel.sub:SetText(S.prof .. DIM .. "  ·  " .. S.label .. "|r")
    ahPanel.cost:SetText(Money(S.total) .. (S.missing and (WARN .. " +?|r") or ""))
    ahPanel.left:SetText(S.left == 0 and (GOOD .. "Everything bought|r")
        or (DIM .. S.left .. (S.left == 1 and " item" or " items") .. " to buy|r"))
    local L = ahList
    BeginList(L)
    ShopList(L, S)
    EndList(L)
end

local Render -- defined below

local function CreateAHPanel()
    ahPanel = CreateFrame("Frame", "ForeverProfGuideAHPanel", UIParent, "BackdropTemplate")
    Flat(ahPanel, C.bg)
    ahPanel:SetSize(AH_W, 440)
    ahPanel:SetFrameStrata("HIGH")
    ahPanel:EnableMouse(true)
    ahPanel:Hide()

    ahPanel.icon = ahPanel:CreateTexture(nil, "ARTWORK")
    ahPanel.icon:SetSize(30, 30)
    ahPanel.icon:SetPoint("TOPLEFT", 12, -12)
    ahPanel.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    local title = FS(ahPanel, 14, C.accent)
    title:SetPoint("TOPLEFT", ahPanel.icon, "TOPRIGHT", 10, -1)
    title:SetText("Shopping list")
    ahPanel.sub = FS(ahPanel, 11, C.text)
    ahPanel.sub:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -3)

    local close = TextButton(ahPanel, "x", 13)
    close:SetSize(22, 22)
    close:SetPoint("TOPRIGHT", -8, -8)
    close:SetScript("OnClick", function() ahPanel:Hide() end)
    close:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:AddLine("Hide until you next open the auction house")
        GameTooltip:AddLine("/fpg ah turns this panel off for good", 1, 1, 1)
        GameTooltip:Show()
    end)
    close:SetScript("OnLeave", function() GameTooltip:Hide() end)

    local line = Fill(ahPanel, "ARTWORK", C.border)
    line:SetHeight(1)
    line:SetPoint("TOPLEFT", 1, -52)
    line:SetPoint("TOPRIGHT", -1, -52)

    ahPanel.left = FS(ahPanel, 12)
    ahPanel.left:SetPoint("TOPLEFT", 14, -62)
    ahPanel.cost = FS(ahPanel, 14)
    ahPanel.cost:SetPoint("TOPRIGHT", -14, -60)
    local hint = FS(ahPanel, 11, C.dim)
    hint:SetPoint("TOPLEFT", 14, -82)
    hint:SetText("Click an item to search for it  ·  Shift-click to link")

    ahScroll, ahList = nil, nil
    local sf, content = MakeScroll(ahPanel, AH_W - 34)
    sf:SetPoint("TOPLEFT", 10, -102)
    sf:SetPoint("BOTTOMRIGHT", -24, 44)
    ahScroll = sf
    ahList = NewList(content, AH_W - 34, true)

    local open = TextButton(ahPanel, "Open full guide")
    open:SetPoint("BOTTOMLEFT", 10, 12)
    open:SetScript("OnClick", function()
        if not (frame and frame:IsShown()) then SlashCmdList.FOREVERPROFGUIDE("") end
    end)
    local refresh = TextButton(ahPanel, "Refresh")
    refresh:SetPoint("BOTTOMRIGHT", -10, 12)
    refresh:SetScript("OnClick", function() Render() end)
end

local function ShowAHPanel()
    if not db.ahPanel then return end
    local ahFrame = AHFrame()
    if not ahFrame then return end
    if not ahPanel then CreateAHPanel() end
    ahPanel:ClearAllPoints()
    ahPanel:SetPoint("TOPLEFT", ahFrame, "TOPRIGHT", 4, 0)
    ahPanel:SetHeight(max(380, min(640, ahFrame:GetHeight() or 440)))
    ahPanel:Show()
    Render()
end

---------------------------------------------------------------------------
-- Drawing both windows
---------------------------------------------------------------------------
Render = function()
    local mainShown = frame and frame:IsShown()
    local ahShown = ahPanel and ahPanel:IsShown()
    if not (mainShown or ahShown) or not GUIDES[currentProf or ""] then return end
    wipe(stepCache)
    local S = Compute(currentProf)
    if mainShown then RenderMain(S) end
    if ahShown then RenderAH(S) end
end

local function SelectProf(prof)
    currentProf = prof
    db.prof = prof
    if mainScroll then mainScroll:SetVerticalScroll(0) end
    if ahScroll then ahScroll:SetVerticalScroll(0) end
    Render()
end

local function CreateUI()
    frame = CreateFrame("Frame", "ForeverProfGuideFrame", UIParent, "BackdropTemplate")
    Flat(frame, C.bg)
    frame:SetSize(W, H)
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

    -- Header: icon, profession, skill bar, cost, close
    frame.icon = frame:CreateTexture(nil, "ARTWORK")
    frame.icon:SetSize(36, 36)
    frame.icon:SetPoint("TOPLEFT", 14, -14)
    frame.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    frame.title = FS(frame, 17)
    frame.title:SetPoint("TOPLEFT", frame.icon, "TOPRIGHT", 12, -1)
    frame.skill = FS(frame, 11, C.dim)
    frame.skill:SetPoint("TOPLEFT", frame.title, "BOTTOMLEFT", 0, -4)
    frame.barBg = Fill(frame, "ARTWORK", { 1, 1, 1, 0.08 })
    frame.barBg:SetSize(180, 4)
    frame.barBg:SetPoint("LEFT", frame.skill, "RIGHT", 10, 0)
    frame.barFill = Fill(frame, "OVERLAY", C.accent)
    frame.barFill:SetHeight(4)
    frame.barFill:SetPoint("LEFT", frame.barBg, "LEFT")

    local close = TextButton(frame, "x", 14)
    close:SetSize(24, 24)
    close:SetPoint("TOPRIGHT", -12, -12)
    close:SetScript("OnClick", function() frame:Hide() end)

    frame.cost = FS(frame, 16)
    frame.cost:SetPoint("TOPRIGHT", close, "TOPLEFT", -16, -2)
    frame.costLabel = FS(frame, 10, C.dim)
    frame.costLabel:SetPoint("BOTTOMRIGHT", frame.cost, "TOPRIGHT", 0, 3)
    frame.source = FS(frame, 10, C.dim)
    frame.source:SetPoint("TOPRIGHT", frame.cost, "BOTTOMRIGHT", 0, -4)

    local headLine = Fill(frame, "ARTWORK", C.border)
    headLine:SetHeight(1)
    headLine:SetPoint("TOPLEFT", 1, -HEADER)
    headLine:SetPoint("TOPRIGHT", -1, -HEADER)

    -- Sidebar with a button per profession
    local side = CreateFrame("Frame", nil, frame, "BackdropTemplate")
    side:SetPoint("TOPLEFT", 1, -HEADER - 1)
    side:SetPoint("BOTTOMLEFT", 1, 1)
    side:SetWidth(SIDEBAR)
    side:SetBackdrop({ bgFile = WHITE })
    side:SetBackdropColor(C.side[1], C.side[2], C.side[3], 1)
    local sideLine = Fill(frame, "ARTWORK", C.border)
    sideLine:SetWidth(1)
    sideLine:SetPoint("TOPLEFT", side, "TOPRIGHT")
    sideLine:SetPoint("BOTTOMLEFT", side, "BOTTOMRIGHT")

    for i, prof in ipairs(ORDER) do
        local b = CreateFrame("Button", nil, side, "BackdropTemplate")
        Flat(b, { 0, 0, 0, 0.4 })
        b:SetSize(38, 38)
        b:SetPoint("TOP", side, "TOP", 0, -10 - (i - 1) * 46)
        b.prof = prof
        b.icon = b:CreateTexture(nil, "ARTWORK")
        b.icon:SetPoint("TOPLEFT", 2, -2)
        b.icon:SetPoint("BOTTOMRIGHT", -2, 2)
        b.icon:SetTexture(ICONS[prof])
        b.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
        local hl = Fill(b, "HIGHLIGHT", { 1, 1, 1, 0.15 })
        hl:SetAllPoints(b.icon)
        b.mark = Fill(side, "OVERLAY", C.accent)
        b.mark:SetSize(3, 38)
        b.mark:SetPoint("TOPLEFT", side, "TOPLEFT", 0, -10 - (i - 1) * 46)
        b:SetScript("OnClick", function()
            PlaySound(SOUNDKIT and SOUNDKIT.IG_CHARACTER_INFO_TAB or 841)
            SelectProf(prof)
        end)
        b:SetScript("OnEnter", function(self)
            local rank, maxR = GetSkill(prof)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:AddLine(prof)
            GameTooltip:AddLine(maxR > 0 and format("Skill %d / %d", rank, maxR) or "Not learned", 1, 1, 1)
            GameTooltip:Show()
        end)
        b:SetScript("OnLeave", function() GameTooltip:Hide() end)
        profButtons[#profButtons + 1] = b
    end

    -- Toolbar: skill range chips, and the auction house panel switch on the right
    local rangeLabel = FS(frame, 11, C.dim)
    rangeLabel:SetPoint("TOPLEFT", LEFT, -HEADER - 18)
    rangeLabel:SetText("SKILL RANGE")
    local prev = rangeLabel
    local entries = { { key = "auto" } }
    for _, b in ipairs(BRACKETS) do tinsert(entries, { key = b.key }) end
    for _, e in ipairs(entries) do
        local chip = MakeChip(frame)
        chip.key = e.key
        chip:SetLabel(e.key == "auto" and "Auto" or e.key)
        chip:SetPoint("LEFT", prev, "RIGHT", prev == rangeLabel and 10 or 6, 0)
        chip:SetScript("OnClick", function()
            if e.key == "auto" then
                db.bracket[currentProf] = nil
            else
                local sel = GetSelection(currentProf) or {}
                sel[e.key] = (not sel[e.key]) or nil
                db.bracket[currentProf] = next(sel) and sel or nil
            end
            if mainScroll then mainScroll:SetVerticalScroll(0) end
            Render()
        end)
        chip:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            if e.key == "auto" then
                GameTooltip:AddLine("Auto")
                GameTooltip:AddLine("Follow your skill: shows the range you're in now. Picking any range turns this off.", 1, 1, 1, true)
            else
                GameTooltip:AddLine("Skill " .. e.key)
                GameTooltip:AddLine("Pick as many ranges as you like. The shopping list and steps cover all of them. Remembered per profession.", 1, 1, 1, true)
            end
            GameTooltip:Show()
        end)
        chip:SetScript("OnLeave", function() GameTooltip:Hide() end)
        chips[#chips + 1] = chip
        prev = chip
    end

    local ahChip = MakeChip(frame)
    ahChip.key = "ah"
    ahChip:SetLabel("List at auction house")
    ahChip:SetPoint("TOPRIGHT", -26, -HEADER - 13)
    ahChip:SetScript("OnClick", function()
        db.ahPanel = not db.ahPanel
        if db.ahPanel then ShowAHPanel() elseif ahPanel then ahPanel:Hide() end
        Render()
    end)
    ahChip:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:AddLine("Shopping list at the auction house")
        GameTooltip:AddLine("Shows this profession's shopping list next to the auction house window. Click an item there to search for it.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    ahChip:SetScript("OnLeave", function() GameTooltip:Hide() end)
    chips[#chips + 1] = ahChip

    -- Content
    local sf, content = MakeScroll(frame, MAIN_W)
    sf:SetPoint("TOPLEFT", LEFT, -HEADER - 46)
    sf:SetPoint("BOTTOMRIGHT", -26, 12)
    mainScroll = sf
    mainList = NewList(content, MAIN_W, false)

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
    if pending then return end
    if not ((frame and frame:IsShown()) or (ahPanel and ahPanel:IsShown())) then return end
    pending = true
    C_Timer.After(0.5, function() pending = false; Render() end)
end

local ev = CreateFrame("Frame")
ev:RegisterEvent("PLAYER_LOGIN")
ev:SetScript("OnEvent", function(self, event)
    if event == "PLAYER_LOGIN" then
        ForeverProfGuideDB = ForeverProfGuideDB or {}
        db = ForeverProfGuideDB
        db.bracket = db.bracket or {}
        if db.ahPanel == nil then db.ahPanel = true end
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
        self:RegisterEvent("AUCTION_HOUSE_SHOW")
        self:RegisterEvent("AUCTION_HOUSE_CLOSED")
        self:RegisterEvent("TRADE_SKILL_SHOW")
        self:RegisterEvent("GET_ITEM_INFO_RECEIVED")
    elseif event == "AUCTION_HOUSE_SHOW" then
        -- The auction house window finishes opening after this event
        C_Timer.After(0, ShowAHPanel)
    elseif event == "AUCTION_HOUSE_CLOSED" then
        if ahPanel then ahPanel:Hide() end
        QueueRender()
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
    if msg == "ah" then
        db.ahPanel = not db.ahPanel
        print("|cffffc740Forever Prof Guide:|r shopping list at the auction house " .. (db.ahPanel and "on" or "off") .. ".")
        if db.ahPanel then ShowAHPanel() elseif ahPanel then ahPanel:Hide() end
        Render()
        return
    end
    local pick
    if msg ~= "" then
        for _, p in ipairs(ORDER) do
            if p:lower():sub(1, #msg) == msg then pick = p break end
        end
    end
    Toggle(pick)
end
