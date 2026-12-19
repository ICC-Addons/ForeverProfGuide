local ADDON, ns = ...
local ITEMS, GUIDES, ORDER, RECIPES = ns.ITEMS, ns.GUIDES, ns.ORDER, ns.RECIPES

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
-- Pricing: Auctioneer, Auctionator or TradeSkillMaster, whichever is loaded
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

-- Each source returns total, unitLow, listedCount, short for qty of an item,
-- or nil if it has no price. short = how many had to be priced at market value.
local SOURCES = {
    {
        key = "auctioneer", name = "Auctioneer",
        ready = function() return AucReady() ~= nil end,
        -- Walks up the cheapest buyouts from the last scan
        price = function(id, qty)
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
        end,
    },
    {
        key = "auctionator", name = "Auctionator",
        ready = function()
            return Auctionator and Auctionator.API and Auctionator.API.v1
                and Auctionator.API.v1.GetAuctionPriceByItemID ~= nil
        end,
        -- Lowest buyout from the last scan
        price = function(id, qty)
            local ok, v = pcall(Auctionator.API.v1.GetAuctionPriceByItemID, ADDON, id)
            if ok and type(v) == "number" and v > 0 then return v * qty, v, 0, 0 end
        end,
    },
    {
        key = "tsm", name = "TradeSkillMaster",
        ready = function() return TSM_API and TSM_API.GetCustomPriceValue ~= nil end,
        -- Lowest buyout, then recent and market value
        price = function(id, qty)
            for _, source in ipairs({ "DBMinBuyout", "DBRecent", "DBMarket" }) do
                local ok, v = pcall(TSM_API.GetCustomPriceValue, source, "i:" .. id)
                if ok and type(v) == "number" and v > 0 then return v * qty, v, 0, 0 end
            end
        end,
    },
}
local SOURCE_BY_KEY = {}
for _, s in ipairs(SOURCES) do SOURCE_BY_KEY[s.key] = s end

local usedSources = {} -- names of the sources that priced something in this render

-- The sources to try, in order: the one picked with /fpg prices, or all loaded ones.
local function ActiveSources()
    local pick = db and SOURCE_BY_KEY[db.priceSource or ""]
    if pick then return pick.ready() and { pick } or {} end
    local list = {}
    for _, s in ipairs(SOURCES) do if s.ready() then list[#list + 1] = s end end
    return list
end

local function PriceFor(id, qty)
    if qty <= 0 then return 0, nil, 0, 0 end
    for _, s in ipairs(ActiveSources()) do
        local total, low, listed, short = s.price(id, qty)
        if total then
            usedSources[s.name] = true
            return total, low, listed, short
        end
    end
    return nil, nil, 0, qty
end

-- "Auctioneer + TradeSkillMaster" for the prices shown, or why there are none.
local function PriceSourceText()
    local names = {}
    for _, s in ipairs(SOURCES) do if usedSources[s.name] then names[#names + 1] = s.name end end
    if #names > 0 then return "Prices: " .. table.concat(names, " + ") end
    local pick = db and SOURCE_BY_KEY[db.priceSource or ""]
    if pick then return pick.ready() and ("Prices: " .. pick.name .. " (no data yet)") or (pick.name .. " isn't loaded") end
    if #ActiveSources() > 0 then return "No prices yet - scan the auction house" end
    return "No auction addon loaded"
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

-- Cost to make count of an item yourself from its recipe's materials at AH
-- prices. Returns total, crafts, recipe (nil if it has no recipe or no prices).
local function MakeCost(id, count)
    local r = RECIPES[id]
    if not r or count <= 0 then return nil end
    local crafts = ceil(count / (r.makes or 1))
    local total = 0
    for _, m in ipairs(r.mats) do
        local cost = PriceFor(m[1], crafts * m[2])
        if not cost then return nil end
        total = total + cost
    end
    return total, crafts, r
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
            local row = { id = id, need = need[id], have = have, buy = buy, cost = cost, low = low, listed = listed, short = short }
            if buy > 0 and cost then
                local mk, crafts, recipe = MakeCost(id, buy)
                if mk and mk < cost * 0.95 then
                    row.make = { cost = mk, crafts = crafts, recipe = recipe, saves = cost - mk }
                end
            end
            tinsert(rows, row)
        end
    end
    return rows
end

---------------------------------------------------------------------------
-- Training and recipe costs. Prices come from trainers and vendors you
-- open (saved for every character); rank prices start at the standard ones.
---------------------------------------------------------------------------
local RANKS, RANK_SPECIAL, RECIPE_SOURCE = ns.RANKS, ns.RANK_SPECIAL, ns.RECIPE_SOURCE

local function CharKey()
    return (UnitName("player") or "?") .. "-" .. (GetRealmName and GetRealmName() or "")
end

-- Recipes this character knows, by name
local function KnownSet()
    local k = CharKey()
    db.known[k] = db.known[k] or {}
    return db.known[k]
end

local function ScannedProf(prof)
    local s = db.scanned[CharKey()]
    return s and s[prof]
end

local function RecipeName(name)
    return (name:gsub(" %(extra%)$", ""))
end

-- Rows for the ranks and recipes still needed in the selected ranges.
-- Returns { rows, total, missing, learned }
local function BuildTraining(prof, skill, maxRank, ranges)
    local out = { rows = {}, total = 0, missing = false, learned = 0 }
    local costs = db.costs
    local top = 0
    for _, r in ipairs(ranges) do top = max(top, r[2]) end

    for i, rk in ipairs(RANKS) do
        local prevCap = i > 1 and RANKS[i - 1].cap or 0
        if maxRank < rk.cap and top > max(prevCap, skill) then
            local row = { kind = "rank", name = rk.name .. " " .. prof, at = max(1, prevCap), level = rk.level }
            local special = RANK_SPECIAL[prof] and RANK_SPECIAL[prof][rk.name]
            if special and special.kind == "quest" then
                row.cost, row.quest, row.where = 0, true, special.where
            elseif special then
                row.cost, row.where, row.seenAt = costs.vendor[special.item], special.where, costs.where[special.item]
            else
                row.cost = costs.train["#" .. prof .. ":" .. rk.name]
                row.seenAt = costs.where["#" .. prof .. ":" .. rk.name]
                if not row.cost then row.cost, row.standard = rk.cost, true end
                row.where = "Any " .. prof .. " trainer"
            end
            tinsert(out.rows, row)
        end
    end

    local known, seen = KnownSet(), {}
    for _, step in ipairs(GUIDES[prof].steps) do
        if Remaining(step, skill, ranges) > 0 then
            for _, craft in ipairs((StepCrafts(step))) do
                local name = RecipeName(craft[2])
                if not seen[name] and not name:find("^Quest:") then
                    seen[name] = true
                    if known[name] then
                        out.learned = out.learned + 1
                    else
                        local src = RECIPE_SOURCE[name] or { kind = "trainer" }
                        local row = { kind = "recipe", name = name, at = step.from, src = src, where = src.where }
                        if src.kind == "quest" then
                            row.cost, row.quest = 0, true
                        else
                            row.cost = costs.train[name] or costs.vendor[name]
                            row.seenAt = costs.where[name]
                        end
                        tinsert(out.rows, row)
                    end
                end
            end
        end
    end

    for _, row in ipairs(out.rows) do
        if row.cost then out.total = out.total + row.cost else out.missing = true end
    end
    tsort(out.rows, function(a, b)
        if a.at ~= b.at then return a.at < b.at end
        return a.kind == "rank" and b.kind ~= "rank"
    end)
    return out
end

local function RankOf(name, sub)
    for _, rk in ipairs(RANKS) do
        if sub == rk.name or name == rk.name or name:find("^" .. rk.name .. " ") then return rk.name end
    end
end

-- Trainer window: remember prices, and which recipes you already know.
local function ScanTrainer()
    if not (GetNumTrainerServices and GetTrainerServiceInfo) then return end
    local ok, n = pcall(GetNumTrainerServices)
    if not ok or not n then return end
    local npc = UnitName("npc")
    local known = KnownSet()
    for i = 1, n do
        local name, sub, kind = GetTrainerServiceInfo(i)
        if name and kind ~= "header" then
            local cost
            if GetTrainerServiceCost then
                local okc, c = pcall(GetTrainerServiceCost, i)
                if okc and type(c) == "number" then cost = c end
            end
            local line
            if GetTrainerServiceSkillLine then
                local okl, l = pcall(GetTrainerServiceSkillLine, i)
                if okl then line = l end
            end
            local rank = RankOf(name, sub)
            local prof = (GUIDES[name] and name) or (GUIDES[line or ""] and line)
            if not prof and rank then
                for p in pairs(GUIDES) do
                    if name:find(p:sub(1, 5), 1, true) then prof = p break end
                end
            end
            if rank and prof then
                if cost then
                    db.costs.train["#" .. prof .. ":" .. rank] = cost
                    db.costs.where["#" .. prof .. ":" .. rank] = npc
                end
            else
                if cost then
                    db.costs.train[name] = cost
                    db.costs.where[name] = npc
                end
                if kind == "used" then known[name] = true end
            end
        end
    end
end

-- Merchant window: remember the price of any recipe or rank book it sells.
local RECIPE_PREFIX = { Pattern = true, Plans = true, Schematic = true, Formula = true, Recipe = true, Manual = true }
local BOOKS = {}
for _, ranks in pairs(RANK_SPECIAL) do
    for _, r in pairs(ranks) do if r.item then BOOKS[r.item] = true end end
end

local function ScanMerchant()
    if not (GetMerchantNumItems and GetMerchantItemInfo) then return end
    local npc = UnitName("npc")
    for i = 1, GetMerchantNumItems() do
        local name, _, price = GetMerchantItemInfo(i)
        if name and type(price) == "number" and price > 0 then
            local prefix, rest = name:match("^(%a+): (.+)$")
            local key = (prefix and RECIPE_PREFIX[prefix] and rest) or (BOOKS[name] and name)
            if key then
                db.costs.vendor[key] = price
                db.costs.where[key] = npc
            end
        end
    end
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
-- Look: the shared ICC-Addons theme (Theme.lua)
---------------------------------------------------------------------------
local T = ns.Theme
local FONT, WHITE, C = T.FONT, T.WHITE, T.C
local DIM, ACCENT, GOOD, WARN, BLUE, MATE = T.DIM, T.ACCENT, T.GOOD, T.WARN, T.BLUE, "|cffaaaaff"
local CHECK = T.CHECK
local Flat, Fill, FS = T.Flat, T.Fill, T.FS
local TextButton, MakeChip, MakeScroll = T.TextButton, T.MakeChip, T.MakeScroll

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
    local mk = self.make
    if mk then
        local r = mk.recipe
        local parts = {}
        for _, m in ipairs(r.mats) do tinsert(parts, (mk.crafts * m[2]) .. " " .. ItemName(m[1])) end
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("Cheaper to make yourself", 0.35, 0.85, 0.45)
        GameTooltip:AddLine(format("%d crafts from %s costs %s, saving %s.", mk.crafts,
            table.concat(parts, " + "), Money(mk.cost), Money(mk.saves)), 1, 1, 1, true)
        local rank, maxR = GetSkill(r.prof)
        if maxR == 0 then
            GameTooltip:AddLine(format("Needs %s %d. You don't have %s.", r.prof, r.skill, r.prof), 1, 0.4, 0.35, true)
        elseif rank < r.skill then
            GameTooltip:AddLine(format("Needs %s %d. You have %d.", r.prof, r.skill, rank), 1, 0.6, 0.2, true)
        else
            GameTooltip:AddLine(format("You can make it: %s %d.", r.prof, rank), 0.35, 0.85, 0.45)
        end
    end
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
        local extra = info.vendor and (DIM .. "  vendor|r") or ""
        if data.make then
            extra = extra .. GOOD .. (L.compact and "  make it" or ("  make it, saves " .. Money(data.make.saves))) .. "|r"
        end
        r.name:SetText(ItemColorName(data.id) .. extra)
        r.make = data.make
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
-- Training and recipes
---------------------------------------------------------------------------
local KIND_TEXT = { trainer = "Trainer", vendor = "Vendor", quest = "Quest", drop = "World drop" }

local function TrainEnter(self)
    local d = self.data
    if not d then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:AddLine(d.name, 1, 1, 1)
    if d.where then GameTooltip:AddLine(d.where, 0.56, 0.72, 0.88, true) end
    if d.kind == "rank" then
        if d.at <= 1 then
            GameTooltip:AddLine("Learn it to start the profession.", 0.8, 0.8, 0.8, true)
        else
            GameTooltip:AddLine(format("Needed to go past %d%s.", d.at,
                d.level and format(". Needs character level %d", d.level) or ""), 0.8, 0.8, 0.8, true)
        end
    else
        GameTooltip:AddLine(format("First used at skill %d.", d.at), 0.8, 0.8, 0.8)
    end
    GameTooltip:AddLine(" ")
    if d.quest then
        GameTooltip:AddLine("Free: it comes from a quest.", 0.35, 0.85, 0.45, true)
    elseif d.src and d.src.kind == "drop" then
        GameTooltip:AddLine("Not sold by a vendor. Search the auction house for it.", 1, 0.6, 0.2, true)
    elseif d.standard then
        GameTooltip:AddLine("Standard trainer price. It updates when you next open a trainer.", 0.8, 0.8, 0.8, true)
    elseif d.cost then
        GameTooltip:AddLine("Price seen at " .. (d.seenAt or "a trainer or vendor") .. ".", 0.35, 0.85, 0.45, true)
    else
        GameTooltip:AddLine("Price not seen yet. Open the trainer or vendor once and the guide remembers it for all your characters.", 1, 0.6, 0.2, true)
    end
    GameTooltip:Show()
end

local function MakeTrainRow(parent)
    local r = CreateFrame("Button", nil, parent)
    r.bg = Fill(r, "BACKGROUND", { 1, 1, 1, 0 })
    r.bg:SetAllPoints()
    local hl = Fill(r, "HIGHLIGHT", { 1, 1, 1, 0.08 })
    hl:SetAllPoints()
    r.at = FS(r, 11, C.dim)
    r.at:SetWidth(30)
    r.at:SetJustifyH("RIGHT")
    r.at:SetPoint("LEFT", 0, 0)
    r.name = FS(r, 12)
    r.name:SetPoint("LEFT", r.at, "RIGHT", 12, 0)
    r.name:SetPoint("RIGHT", r, "RIGHT", -140, 0)
    r.name:SetJustifyH("LEFT")
    r.name:SetWordWrap(false)
    r.cost = FS(r, 12)
    PlaceCol(r.cost, r, SHOP_COLS.full.cost)
    r:SetScript("OnEnter", TrainEnter)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    return r
end

local function TrainList(L, S)
    local TR = S.train
    if #TR.rows == 0 then
        Text(L, GOOD .. "Nothing to train or buy for " .. S.label .. ".|r"
            .. (TR.learned > 0 and (DIM .. "  " .. TR.learned .. " recipes already learned.|r") or ""), 12, 6, 6)
        return
    end
    for i, d in ipairs(TR.rows) do
        local r = Take(L, "train", MakeTrainRow)
        r.data = d
        r.bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.035 or 0)
        r.at:SetText(tostring(d.at))
        local tag
        if d.kind == "rank" then
            tag = d.quest and "Quest" or (d.where and d.where:find(":") and "Book" or "Trainer")
        else
            tag = KIND_TEXT[d.src.kind] or "Trainer"
        end
        local name = d.kind == "rank" and (ACCENT .. d.name .. "|r") or d.name
        r.name:SetText(name .. DIM .. "   " .. tag .. (d.where and d.kind ~= "rank" and ("  ·  " .. d.where) or "") .. "|r")
        if d.quest then
            r.cost:SetText(GOOD .. "free|r")
        elseif d.cost then
            r.cost:SetText(Money(d.cost))
        elseif d.src and d.src.kind == "drop" then
            r.cost:SetText(WARN .. "AH|r")
        else
            r.cost:SetText(WARN .. "?|r")
        end
        Place(L, r, 24, 0)
    end
    local t = Take(L, "total", MakeTotal)
    t.label:SetText("Total")
    t.cost:SetText(Money(TR.total) .. (TR.missing and (WARN .. " +?|r") or ""))
    Place(L, t, 28, 6)
    local notes = {}
    if TR.learned > 0 then tinsert(notes, TR.learned .. " recipes you already know are left out.") end
    if S.maxRank > 0 and not ScannedProf(S.prof) and not S.guide.gathering then
        tinsert(notes, WARN .. "Open your " .. S.prof .. " window once|r" .. DIM .. " so the guide can leave out recipes you already know.")
    end
    if TR.missing then
        tinsert(notes, WARN .. "?|r" .. DIM .. " = price not seen yet. Open the trainer or vendor once and it's remembered for all your characters.")
    end
    tinsert(notes, "Hover a line for where to get it.")
    Text(L, DIM .. table.concat(notes, " ") .. "|r", 11, 4, 4)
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
            local done = S.skill >= step.to
            -- Each entry: title line and the line under it
            local entries = {}
            local losers = {}
            if step.text then
                entries[1] = { title = step.text }
            else
                local crafts
                crafts, losers = StepCrafts(step)
                for _, craft in ipairs(crafts) do
                    local count = ceil(craft[1] * shown)
                    local e = { title = format("|cffffffff%dx|r  %s", count, craft[2]), sub = MatsText(craft.mats, shown) }
                    if current then
                        local total = ceil(craft[1] * Remaining(step, 0, S.ranges))
                        e.progress = format("%d of %d done", max(0, total - count), total)
                    end
                    entries[#entries + 1] = e
                end
            end
            for i, e in ipairs(entries) do
                local r = Take(L, "step", MakeStep)
                local first, last = i == 1, i == #entries
                local text = e.title
                if first and current then
                    text = text .. "     " .. ACCENT .. "you are here|r"
                end
                if e.progress then text = text .. DIM .. "  ·  " .. e.progress .. "|r" end
                if e.sub then text = text .. "\n" .. e.sub end
                if last and frac > 0 and #losers > 0 then
                    text = text .. "\n" .. BLUE .. "Cheapest on your AH. Other option: " .. table.concat(losers, ", ") .. "|r"
                end
                if last and frac > 0 and step.note then
                    text = text .. "\n" .. DIM .. step.note .. "|r"
                end
                r.range:SetText(first and ((done and (CHECK .. " ") or "") .. range) or "+")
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
    S.train = BuildTraining(prof, S.skill, S.maxRank, S.ranges)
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
    ["First Aid"]  = "Interface\\Icons\\Spell_Holy_SealOfSacrifice",
    Mining         = "Interface\\Icons\\Trade_Mining",
    Herbalism      = "Interface\\Icons\\Spell_Nature_NatureTouchGrow",
    Skinning       = "Interface\\Icons\\INV_Misc_Pelt_Wolf_01",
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
    local missing = S.train.missing or (S.missing and not S.guide.gathering)
    if S.guide.gathering then
        frame.costLabel:SetText("TRAINING FOR " .. S.label)
        frame.cost:SetText(Money(S.train.total) .. (missing and (WARN .. " +?|r") or ""))
    else
        frame.costLabel:SetText("BUY + TRAIN FOR " .. S.label)
        frame.cost:SetText(Money(S.total + S.train.total) .. (missing and (WARN .. " +?|r") or ""))
    end
    local srcText = PriceSourceText()
    frame.source:SetText((srcText:find("^Prices") and GOOD or WARN) .. srcText .. "|r")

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
        elseif chip.key == "tracker" then
            chip:SetSelected(db.tracker)
        else
            chip:SetSelected(sel ~= nil and sel[chip.key] == true)
        end
    end

    local L = mainList
    BeginList(L)
    if S.guide.gathering then
        Heading(L, "Where to go", DIM .. "Skill ranges and zones|r")
        StepList(L, S)
        Heading(L, "Training", "Skill  ·  what  ·  cost", 14)
        TrainList(L, S)
    else
        Heading(L, "Shopping list", "What's left of " .. S.label .. " from your skill, minus bags and bank")
        ShopList(L, S)
        if #S.rows > 0 then
            Text(L, DIM .. "Click an item while the auction house is open to search for it. Shift-click to link it. "
                .. "With Auctioneer, cost walks up the cheapest buyouts in your last scan. Auctionator and TSM give one price per item. " .. WARN .. "*|r" .. DIM
                .. " = not enough listed, the rest is priced at market value. " .. GOOD .. "Make it|r" .. DIM
                .. " = cheaper to craft from its materials (hover for details).|r", 11, 4, 4)
        end

        Heading(L, "Training and recipes", "Skill  ·  what  ·  cost", 14)
        TrainList(L, S)

        Heading(L, "Steps", MATE .. "Blue|r" .. DIM .. " = made earlier in the guide  ·  |r" .. CHECK .. DIM .. " = done|r", 14)
        StepList(L, S)
    end

    Heading(L, "Trainers and tips", nil, 14)
    for _, tip in ipairs(S.guide.tips) do Text(L, ACCENT .. "-|r  " .. tip, 12, 6, 6) end
    EndList(L)
end

---------------------------------------------------------------------------
-- The shopping list panel next to the auction house
---------------------------------------------------------------------------
local AH_W = 340

-- Buy mode: steps through the items still to buy, one search per click.
local function UpdateStepper()
    local q, s = ahPanel.queue or {}, ahPanel.stepper
    if #q == 0 then
        s.icon:SetTexture(nil)
        s.label:SetText(GOOD .. "Nothing left to buy|r")
        s.count:SetText("")
        s.prev:Disable(); s.next:Disable(); s.search:Disable()
        return
    end
    local row = q[ahPanel.qi]
    s.icon:SetTexture(ItemIcon(row.id))
    s.label:SetText(ItemColorName(row.id) .. DIM .. "  buy " .. row.buy .. "|r")
    s.count:SetText(DIM .. ahPanel.qi .. "/" .. #q .. "|r")
    s.prev:SetEnabled(#q > 1); s.next:SetEnabled(#q > 1); s.search:Enable()
end

-- delta 0 searches the current item, 1 / -1 moves first. Runs from a click.
local function SearchQueue(delta)
    local q = ahPanel.queue
    if not q or #q == 0 then return end
    ahPanel.qi = (ahPanel.qi - 1 + delta) % #q + 1
    ahPanel.qid = q[ahPanel.qi].id
    UpdateStepper()
    SearchAH(ItemName(ahPanel.qid))
end

local function RenderAH(S)
    -- Keep pointing at the same item; once it's bought, the next one moves up into its place.
    local q = {}
    for _, r in ipairs(S.rows) do if r.buy > 0 then q[#q + 1] = r end end
    ahPanel.queue = q
    local qi = min(max(ahPanel.qi or 1, 1), max(#q, 1))
    for i, r in ipairs(q) do if r.id == ahPanel.qid then qi = i break end end
    ahPanel.qi = qi
    ahPanel.qid = q[qi] and q[qi].id
    UpdateStepper()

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

    -- Buy mode stepper: < [icon  Item  buy 20      2/6] >
    local s = CreateFrame("Frame", nil, ahPanel)
    ahPanel.stepper = s
    s:SetPoint("TOPLEFT", 10, -100)
    s:SetPoint("TOPRIGHT", -10, -100)
    s:SetHeight(30)
    s.prev = TextButton(s, "<", 14)
    s.prev:SetSize(28, 30)
    s.prev:SetPoint("LEFT")
    s.prev:SetScript("OnClick", function() SearchQueue(-1) end)
    s.next = TextButton(s, ">", 14)
    s.next:SetSize(28, 30)
    s.next:SetPoint("RIGHT")
    s.next:SetScript("OnClick", function() SearchQueue(1) end)
    s.search = CreateFrame("Button", nil, s, "BackdropTemplate")
    Flat(s.search, { C.accent[1], C.accent[2], C.accent[3], 0.10 }, { C.accent[1], C.accent[2], C.accent[3], 0.7 })
    s.search:SetPoint("LEFT", s.prev, "RIGHT", 4, 0)
    s.search:SetPoint("RIGHT", s.next, "LEFT", -4, 0)
    s.search:SetHeight(30)
    local shl = Fill(s.search, "HIGHLIGHT", { 1, 1, 1, 0.08 })
    shl:SetAllPoints()
    s.icon = s.search:CreateTexture(nil, "ARTWORK")
    s.icon:SetSize(20, 20)
    s.icon:SetPoint("LEFT", 6, 0)
    s.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    s.count = FS(s.search, 11)
    s.count:SetPoint("RIGHT", -8, 0)
    s.label = FS(s.search, 12)
    s.label:SetPoint("LEFT", s.icon, "RIGHT", 8, 0)
    s.label:SetPoint("RIGHT", s.count, "LEFT", -6, 0)
    s.label:SetJustifyH("LEFT")
    s.label:SetWordWrap(false)
    s.search:SetScript("OnClick", function()
        if (IsShiftKeyDown() or IsControlKeyDown()) and ahPanel.qid then
            local link = ItemLink(ahPanel.qid)
            if link and HandleModifiedItemClick then HandleModifiedItemClick(link) end
            return
        end
        SearchQueue(0)
    end)
    s.search:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:AddLine("Buy mode")
        GameTooltip:AddLine("Click to search for this item. The arrows step through everything you still need, searching as they go. Once you've bought enough, the next item moves up.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    s.search:SetScript("OnLeave", function() GameTooltip:Hide() end)

    ahScroll, ahList = nil, nil
    local sf, content = MakeScroll(ahPanel, AH_W - 34)
    sf:SetPoint("TOPLEFT", 10, -138)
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
-- Crafting tracker: a small panel next to the profession window that follows
-- your skill while you craft
---------------------------------------------------------------------------
local tracker, trackerProf
local TRACK_W = 270
local ALL = { { 0, 300 } }

local function TradeWindow()
    if ProfessionsFrame and ProfessionsFrame:IsShown() then return ProfessionsFrame end
    if TradeSkillFrame and TradeSkillFrame:IsShown() then return TradeSkillFrame end
    if CraftFrame and CraftFrame:IsShown() then return CraftFrame end
end

-- Name of the open profession window's profession
local function OpenTradeSkill()
    if C_TradeSkillUI and C_TradeSkillUI.GetBaseProfessionInfo then
        local ok, info = pcall(C_TradeSkillUI.GetBaseProfessionInfo)
        if ok and type(info) == "table" and GUIDES[info.professionName or ""] then return info.professionName end
    end
    if GetTradeSkillLine then
        local ok, name = pcall(GetTradeSkillLine)
        if ok and GUIDES[name or ""] then return name end
    end
    if CraftFrame and CraftFrame:IsShown() and GetCraftDisplaySkillLine then
        local ok, name = pcall(GetCraftDisplaySkillLine)
        if ok and GUIDES[name or ""] then return name end
    end
end

local function CreateTracker()
    tracker = CreateFrame("Frame", "ForeverProfGuideTracker", UIParent, "BackdropTemplate")
    Flat(tracker, C.bg)
    tracker:SetWidth(TRACK_W)
    tracker:SetFrameStrata("HIGH")
    tracker:EnableMouse(true)
    tracker:Hide()

    tracker.icon = tracker:CreateTexture(nil, "ARTWORK")
    tracker.icon:SetSize(26, 26)
    tracker.icon:SetPoint("TOPLEFT", 10, -10)
    tracker.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    tracker.title = FS(tracker, 13, C.accent)
    tracker.title:SetPoint("TOPLEFT", tracker.icon, "TOPRIGHT", 8, -1)
    tracker.step = FS(tracker, 11, C.dim)
    tracker.step:SetPoint("TOPLEFT", tracker.title, "BOTTOMLEFT", 0, -2)

    local close = TextButton(tracker, "x", 12)
    close:SetSize(20, 20)
    close:SetPoint("TOPRIGHT", -8, -8)
    close:SetScript("OnClick", function() tracker:Hide() end)
    T.Tip(close, "Hide until you next open a profession", "/fpg tracker turns the tracker off for good.")

    tracker.skill = FS(tracker, 13)
    tracker.skill:SetPoint("RIGHT", close, "LEFT", -8, 0)
    tracker.flash = FS(tracker, 16, C.good)
    tracker.flash:SetPoint("RIGHT", tracker.skill, "LEFT", -6, 0)
    tracker.flash:SetAlpha(0)
    local anim = tracker.flash:CreateAnimationGroup()
    local a1 = anim:CreateAnimation("Alpha")
    a1:SetFromAlpha(1); a1:SetToAlpha(0); a1:SetDuration(1.6); a1:SetStartDelay(0.6)
    local a2 = anim:CreateAnimation("Translation")
    a2:SetOffset(0, 10); a2:SetDuration(2.2)
    anim:SetScript("OnPlay", function() tracker.flash:SetAlpha(1) end)
    anim:SetScript("OnFinished", function() tracker.flash:SetAlpha(0) end)
    tracker.flashAnim = anim

    tracker.barBg = Fill(tracker, "ARTWORK", { 1, 1, 1, 0.08 })
    tracker.barBg:SetHeight(4)
    tracker.barBg:SetPoint("TOPLEFT", 10, -44)
    tracker.barBg:SetPoint("TOPRIGHT", -10, -44)
    tracker.barFill = Fill(tracker, "OVERLAY", C.accent)
    tracker.barFill:SetHeight(4)
    tracker.barFill:SetPoint("LEFT", tracker.barBg, "LEFT")

    tracker.body = FS(tracker, 12)
    tracker.body:SetPoint("TOPLEFT", 12, -58)
    tracker.body:SetWidth(TRACK_W - 24)
    tracker.body:SetJustifyH("LEFT")
    tracker.body:SetWordWrap(true)
    tracker.body:SetSpacing(3)

    local open = TextButton(tracker, "Open full guide")
    open:SetPoint("BOTTOMLEFT", 10, 10)
    open:SetScript("OnClick", function()
        if not (frame and frame:IsShown()) then SlashCmdList.FOREVERPROFGUIDE(trackerProf:lower()) end
    end)

    -- Hide along with the profession window
    tracker:SetScript("OnUpdate", function(self, elapsed)
        self.check = (self.check or 0) + elapsed
        if self.check < 0.5 then return end
        self.check = 0
        if not TradeWindow() then self:Hide() end
    end)
end

local function RenderTracker()
    local guide = GUIDES[trackerProf or ""]
    if not guide then tracker:Hide() return end
    local skill, maxRank = GetSkill(trackerProf)
    if tracker.lastProf == trackerProf and tracker.lastSkill and skill > tracker.lastSkill then
        tracker.flash:SetText("+" .. (skill - tracker.lastSkill))
        tracker.flashAnim:Stop()
        tracker.flashAnim:Play()
    end
    tracker.lastProf, tracker.lastSkill = trackerProf, skill

    tracker.icon:SetTexture(ICONS[trackerProf])
    tracker.title:SetText(trackerProf)
    tracker.skill:SetText(format("|cffffffff%d|r" .. DIM .. " / %d|r", skill, maxRank))

    local step, nextStep
    for i, st in ipairs(guide.steps) do
        if skill < st.to then step, nextStep = st, guide.steps[i + 1] break end
    end
    local lines = {}
    if not step then
        tracker.step:SetText("")
        tracker.barFill:SetWidth(max(1, tracker.barBg:GetWidth()))
        lines[1] = GOOD .. "You've finished the guide.|r"
    else
        tracker.step:SetText(format("Step %d-%d", step.from, step.to))
        local into = min(1, max(0, (skill - step.from) / (step.to - step.from)))
        tracker.barFill:SetWidth(max(1, tracker.barBg:GetWidth() * into))
        local frac = Remaining(step, skill, ALL)
        for _, craft in ipairs((StepCrafts(step))) do
            local left = ceil(craft[1] * frac)
            lines[#lines + 1] = format("Make |cffffffff%d|r  %s", left, craft[2])
            for _, m in ipairs(craft.mats) do
                local needQ = ceil(m[2] * frac)
                local have = GetItemCount and GetItemCount(m[1]) or 0
                local color = have >= needQ and GOOD or (m[3] and MATE or WARN)
                lines[#lines + 1] = format("     %s%d / %d|r  %s", color, have, needQ, ItemName(m[1]))
            end
        end
        if step.note then lines[#lines + 1] = DIM .. step.note .. "|r" end
        if nextStep then
            local what = nextStep.crafts and nextStep.crafts[1] and nextStep.crafts[1][2]
                or (nextStep.choices and nextStep.choices[1][1][2]) or "see the guide"
            lines[#lines + 1] = DIM .. "Next at " .. nextStep.from .. ": " .. what .. "|r"
        end
    end
    tracker.body:SetText(table.concat(lines, "\n"))
    tracker:SetHeight(58 + tracker.body:GetStringHeight() + 44)
end

local function ShowTracker()
    if not db.tracker then return end
    local win = TradeWindow()
    local prof = win and OpenTradeSkill()
    if not prof or GUIDES[prof].gathering then
        if tracker then tracker:Hide() end
        return
    end
    if not tracker then CreateTracker() end
    trackerProf = prof
    tracker:ClearAllPoints()
    tracker:SetPoint("TOPLEFT", win, "TOPRIGHT", 4, 0)
    tracker:Show()
    RenderTracker()
end

---------------------------------------------------------------------------
-- Drawing all the windows
---------------------------------------------------------------------------
Render = function()
    wipe(stepCache)
    wipe(usedSources)
    if tracker and tracker:IsShown() then RenderTracker() end
    local mainShown = frame and frame:IsShown()
    local ahShown = ahPanel and ahPanel:IsShown()
    if not (mainShown or ahShown) or not GUIDES[currentProf or ""] then return end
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
    -- Click the price source to switch: Auto, then each loaded auction addon
    local srcBtn = CreateFrame("Button", nil, frame)
    srcBtn:SetPoint("TOPLEFT", frame.source, "TOPLEFT", -4, 3)
    srcBtn:SetPoint("BOTTOMRIGHT", frame.source, "BOTTOMRIGHT", 4, -3)
    local srcHl = Fill(srcBtn, "HIGHLIGHT", { 1, 1, 1, 0.08 })
    srcHl:SetAllPoints()
    srcBtn:SetScript("OnClick", function(self)
        local keys = { "auto" }
        for _, s in ipairs(SOURCES) do if s.ready() then keys[#keys + 1] = s.key end end
        local cur = db.priceSource or "auto"
        local nextKey = keys[1]
        for i, k in ipairs(keys) do if k == cur then nextKey = keys[i % #keys + 1] break end end
        db.priceSource = nextKey ~= "auto" and nextKey or nil
        Render()
        self:GetScript("OnEnter")(self)
    end)
    srcBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:AddLine("Price source")
        local pick = SOURCE_BY_KEY[db.priceSource or ""]
        GameTooltip:AddLine(pick and ("Using " .. pick.name .. " only.")
            or "Auto: Auctioneer first, then Auctionator, then TradeSkillMaster, for each item.", 1, 1, 1, true)
        for _, s in ipairs(SOURCES) do
            GameTooltip:AddDoubleLine(s.name, s.ready() and "loaded" or "not loaded",
                0.8, 0.8, 0.8, s.ready() and 0.35 or 0.6, s.ready() and 0.85 or 0.6, s.ready() and 0.45 or 0.6)
        end
        GameTooltip:AddLine("Click to switch.", 0.56, 0.72, 0.88)
        GameTooltip:Show()
    end)
    srcBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)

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
    ahChip:SetLabel("At auction house")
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

    local trackChip = MakeChip(frame)
    trackChip.key = "tracker"
    trackChip:SetLabel("Tracker")
    trackChip:SetPoint("RIGHT", ahChip, "LEFT", -6, 0)
    trackChip:SetScript("OnClick", function()
        db.tracker = not db.tracker
        if db.tracker then ShowTracker() elseif tracker then tracker:Hide() end
        Render()
    end)
    T.Tip(trackChip, "Crafting tracker", "Shows a small panel next to your profession window with what to make now, your materials, and each skill-up as it happens.")
    chips[#chips + 1] = trackChip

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

-- Profession window: remember which recipes this character knows.
local function ScanKnown()
    local prof = OpenTradeSkill()
    if not prof then return end
    local known, found = KnownSet(), 0
    local function add(name)
        if name then known[name] = true; found = found + 1 end
    end
    if C_TradeSkillUI and C_TradeSkillUI.GetAllRecipeIDs and C_TradeSkillUI.GetRecipeInfo then
        pcall(function()
            for _, id in ipairs(C_TradeSkillUI.GetAllRecipeIDs() or {}) do
                local info = C_TradeSkillUI.GetRecipeInfo(id)
                if info and info.learned then add(info.name) end
            end
        end)
    end
    if GetNumTradeSkills and GetTradeSkillInfo then
        pcall(function()
            for i = 1, GetNumTradeSkills() do
                local name, kind = GetTradeSkillInfo(i)
                if kind ~= "header" and kind ~= "subheader" then add(name) end
            end
        end)
    end
    if CraftFrame and CraftFrame:IsShown() and GetNumCrafts and GetCraftInfo then
        pcall(function()
            for i = 1, GetNumCrafts() do
                local name, _, kind = GetCraftInfo(i)
                if kind ~= "header" then add(name) end
            end
        end)
    end
    if found > 0 then
        local k = CharKey()
        db.scanned[k] = db.scanned[k] or {}
        db.scanned[k][prof] = true
    end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local pending = false
local function QueueRender()
    if pending then return end
    if not ((frame and frame:IsShown()) or (ahPanel and ahPanel:IsShown()) or (tracker and tracker:IsShown())) then return end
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
        db.known = db.known or {}
        db.scanned = db.scanned or {}
        db.costs = db.costs or {}
        db.costs.train = db.costs.train or {}
        db.costs.vendor = db.costs.vendor or {}
        db.costs.where = db.costs.where or {}
        if db.ahPanel == nil then db.ahPanel = true end
        if db.tracker == nil then db.tracker = true end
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
        -- Events that only some clients have: skip any this one doesn't know
        for _, e in ipairs({ "TRADE_SKILL_CLOSE", "TRADE_SKILL_LIST_UPDATE", "CRAFT_SHOW", "CRAFT_UPDATE",
                             "TRAINER_SHOW", "TRAINER_UPDATE", "MERCHANT_SHOW", "MERCHANT_UPDATE" }) do
            pcall(self.RegisterEvent, self, e)
        end
        self:RegisterEvent("GET_ITEM_INFO_RECEIVED")
    elseif event == "AUCTION_HOUSE_SHOW" then
        -- The auction house window finishes opening after this event
        C_Timer.After(0, ShowAHPanel)
    elseif event == "AUCTION_HOUSE_CLOSED" then
        if ahPanel then ahPanel:Hide() end
        QueueRender()
    elseif event == "TRAINER_SHOW" or event == "TRAINER_UPDATE" then
        ScanTrainer()
        QueueRender()
    elseif event == "MERCHANT_SHOW" or event == "MERCHANT_UPDATE" then
        ScanMerchant()
        QueueRender()
    elseif event == "TRADE_SKILL_SHOW" or event == "CRAFT_SHOW" then
        -- The profession window finishes opening after this event
        C_Timer.After(0, ShowTracker)
        C_Timer.After(0.2, ScanKnown)
        if frame and frame:IsShown() then
            local name = OpenTradeSkill()
            if name and name ~= currentProf then SelectProf(name) return end
        end
        QueueRender()
    elseif event == "TRADE_SKILL_CLOSE" then
        if tracker then tracker:Hide() end
    elseif event == "TRADE_SKILL_LIST_UPDATE" then
        -- Switching professions with the window open
        if tracker and tracker:IsShown() and OpenTradeSkill() ~= trackerProf then ShowTracker() end
        ScanKnown()
        QueueRender()
    elseif event == "CRAFT_UPDATE" then
        ScanKnown()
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
    elseif msg:match("^prices") then
        local arg = msg:match("^prices%s+(%S+)")
        if arg == "auto" then
            db.priceSource = nil
        elseif arg then
            local found
            for _, s in ipairs(SOURCES) do
                if s.key:sub(1, #arg) == arg or s.name:lower():sub(1, #arg) == arg then found = s break end
            end
            if not found then print("|cffffc740Forever Prof Guide:|r use /fpg prices auto | auctioneer | auctionator | tsm") return end
            db.priceSource = found.key
        end
        local pick = SOURCE_BY_KEY[db.priceSource or ""]
        print("|cffffc740Forever Prof Guide:|r prices from " .. (pick and pick.name or "Auto (Auctioneer, Auctionator, TSM)") .. ".")
        for _, s in ipairs(SOURCES) do
            print("   " .. s.name .. ": " .. (s.ready() and "|cff59d973loaded|r" or "|cff8f8f99not loaded|r"))
        end
        Render()
        return
    elseif msg == "tracker" then
        db.tracker = not db.tracker
        print("|cffffc740Forever Prof Guide:|r crafting tracker " .. (db.tracker and "on" or "off") .. ".")
        if db.tracker then ShowTracker() elseif tracker then tracker:Hide() end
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

-- ICC-Addons minimap button (see Theme.lua)
select(2, ...).Theme.AddLauncher({
    name = "Forever Prof Guide",
    icon = "Interface\\Icons\\Trade_BlackSmithing",
    desc = "Leveling steps and shopping lists",
    onClick = function() SlashCmdList.FOREVERPROFGUIDE("") end,
})
