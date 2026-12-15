local addonName, ns = ...
-- Core.lua
-- MendeLedger keeps a long-term ledger of the daily prices Auctionator scans.
-- Auctionator forgets prices after its history window (21 days by default);
-- MendeLedger copies each day into MendeLedgerDB, packed small (Codec.lua),
-- so the history keeps growing and can be searched and graphed (UI.lua).
--
-- This file: shared helpers, SavedVariables (created in ADDON_LOADED and
-- merged onto defaults), the one event frame with its handler table, the
-- out-of-combat queue, the background job runner, the capability probe and
-- the /mendel command.
--
-- The only unit data MendeLedger reads is about the player:
--   * UnitFactionGroup("player") and UnitGUID("player") (passed straight to
--     C_BattleNet.GetGameAccountInfoByGUID) for the auction house (Ledger.lua)
--   * UnitGUID("player") as a whole string, as the key of the account-wide
--     character table, and UnitName("player") shown beside it (Books.lua);
--     the GUID is never parsed, and a secret name is simply not stored
-- It never reads health or power, other units, the combat log or secure
-- snippets, and never keys anything by realm. Values from game APIs (faction,
-- region, rules, item names, links, settings, build info) go through
-- ns.Text / ns.Num / ns.IsSecret, which drop Midnight "secret" values before
-- anything compares, branches on, prints or does arithmetic with them.
--
-- Lines marked RETEST depend on the client build; check them when the
-- interface number moves off 16001.

local ML = {}
ns.ML = ML
_G.MendeLedger = ML

ML.VERSION          = "0.4.4"
ML.TESTED_INTERFACE = 16001                                   -- RETEST: the build this was written against
ML.PREFIX           = "|cffe6b422MendeLedger:|r "

local floor = math.floor

-------------------------------------------------------------------------------
-- Secret-value guards
-------------------------------------------------------------------------------
local issecretvalue = issecretvalue                           -- RETEST: Midnight secret values

function ns.IsSecret(v)
    if v == nil or issecretvalue == nil then return false end
    return issecretvalue(v) and true or false
end

-- A usable string from a game API, or nil (secret, empty or not a string)
function ns.Text(v)
    if type(v) ~= "string" or ns.IsSecret(v) or v == "" then return nil end
    return v
end

-- A usable number, or nil (secret, NaN or not a number)
function ns.Num(v)
    if type(v) ~= "number" or ns.IsSecret(v) then return nil end
    if v ~= v then return nil end
    return v
end

function ns.Print(msg)
    print(ML.PREFIX .. tostring(msg))
end

function ns.Trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- pcall here only isolates Lua errors from optional APIs; it does not make a
-- protected call safe, and nothing in MendeLedger makes protected calls.
local function PassResults(ok, ...)
    if ok then return ... end
    return nil
end

function ns.SafeCall(fn, ...)
    if type(fn) ~= "function" then return nil end
    return PassResults(pcall(fn, ...))       -- every return value (C_Item.GetItemInfo has 17)
end

-------------------------------------------------------------------------------
-- Numbers, money, sizes, dates
-------------------------------------------------------------------------------
function ns.Commas(n)
    n = ns.Num(n) or 0
    local s = ("%.0f"):format(n)
    local neg = s:sub(1, 1) == "-"
    if neg then s = s:sub(2) end
    local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    if out:sub(1, 1) == "," then out = out:sub(2) end
    return (neg and "-" or "") .. out
end

function ns.Bytes(n)
    n = ns.Num(n) or 0
    if n < 1024 then return ("%d bytes"):format(n) end
    if n < 1024 * 1024 then return ("%.0f KB"):format(n / 1024) end
    return ("%.1f MB"):format(n / (1024 * 1024))
end

local GOLD, SILVER, COPPER = "|cffffd700", "|cffc7c7cf", "|cffeda55f"

-- Money with coin icons, like the game's own price displays
function ns.Coins(copper)
    copper = ns.Num(copper)
    if not copper then return "|cff9d9d9d—|r" end
    copper = floor(copper + 0.5)
    if GetCoinTextureString then                              -- RETEST
        local s = ns.SafeCall(GetCoinTextureString, copper, 12)
        if type(s) == "string" then return s end
    end
    return ns.Money(copper)
end

-- Compact coloured text with the two biggest units: "12g 50s", "7s 25c", "40c"
function ns.Money(copper)
    copper = ns.Num(copper)
    if not copper then return "|cff9d9d9d—|r" end
    copper = floor(copper + 0.5)
    local g, s, c = floor(copper / 10000), floor((copper % 10000) / 100), copper % 100
    if g > 0 then
        if s > 0 and g < 1000 then return ("%s%s|rg %s%d|rs"):format(GOLD, ns.Commas(g), SILVER, s) end
        return ("%s%s|rg"):format(GOLD, ns.Commas(g))
    end
    if s > 0 then
        if c > 0 then return ("%s%d|rs %s%d|rc"):format(SILVER, s, COPPER, c) end
        return ("%s%d|rs"):format(SILVER, s)
    end
    return ("%s%d|rc"):format(COPPER, c)
end

-- The same without colours, for greyed-out amounts: "12g 50s"
function ns.PlainMoney(copper)
    copper = ns.Num(copper)
    if not copper then return "—" end
    return (ns.Money(copper):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""))
end

-- Graph axis labels: "1.5g", "50s", "40c"
function ns.AxisMoney(copper)
    copper = ns.Num(copper) or 0
    if copper >= 10000 then
        local g = copper / 10000
        if g >= 100 or floor(g) == g then return ("%sg"):format(ns.Commas(floor(g + 0.5))) end
        return (("%.1f"):format(g):gsub("%.0$", "")) .. "g"
    end
    if copper >= 100 then
        local s = copper / 100
        if floor(s) == s then return ("%ds"):format(s) end
        return (("%.1f"):format(s):gsub("%.0$", "")) .. "s"
    end
    return ("%dc"):format(floor(copper + 0.5))
end

-- Money with each coin letter in its own colour (g gold, s silver, c copper)
-- and the digits in numHex (a "|cffrrggbb" code), or, without it, in the
-- colour of the text around them. sign ("+" or "-") takes the digits' colour.
-- The same amounts as ns.Money: "12g 50s", "3s 20c", "45c".
local COIN_HEX = { g = GOLD, s = SILVER, c = COPPER }
local function MoneyParts(copper)
    local g, s, c = floor(copper / 10000), floor((copper % 10000) / 100), copper % 100
    if g > 0 then
        if s > 0 and g < 1000 then return { ns.Commas(g), "g", tostring(s), "s" } end
        return { ns.Commas(g), "g" }
    end
    if s > 0 then
        if c > 0 then return { tostring(s), "s", tostring(c), "c" } end
        return { tostring(s), "s" }
    end
    return { tostring(c), "c" }
end
local function Digits(text, numHex) return numHex and (numHex .. text .. "|r") or text end
function ns.CoinMoney(copper, numHex, sign)
    copper = ns.Num(copper)
    if not copper then return "|cff9d9d9d—|r" end
    local p = MoneyParts(floor(copper + 0.5))
    local out = {}
    for i = 1, #p, 2 do
        local unit = p[i + 1]
        out[#out + 1] = Digits(((i == 1 and sign) or "") .. p[i], numHex) .. COIN_HEX[unit] .. unit .. "|r"
    end
    return table.concat(out, " ")
end
-- A graph axis label ("1.5g", "50s") with its coin letter coloured
function ns.CoinAxis(copper, numHex, sign)
    local num, unit = ns.AxisMoney(copper):match("^(.-)([gsc])$")
    return Digits((sign or "") .. num, numHex) .. COIN_HEX[unit] .. unit .. "|r"
end

-- Auctionator counts days from 1 Jan 2020, local time. Use its own constant
-- when it is there so both ledgers agree on what "a day" is.
local day0
function ns.ScanDay0()
    if not day0 then
        local A = rawget(_G, "Auctionator")
        local c = type(A) == "table" and type(A.Constants) == "table" and ns.Num(A.Constants.SCAN_DAY_0)   -- RETEST
        day0 = c or time({ year = 2020, month = 1, day = 1, hour = 0 })
    end
    return day0
end

function ns.Today()
    return floor((time() - ns.ScanDay0()) / 86400)
end

-- noon of that day, so daylight saving never shifts the date
function ns.DayTime(day)
    return ns.ScanDay0() + day * 86400 + 43200
end

function ns.DayLabel(day)                 -- "Nov 4"
    if not day then return "?" end
    local t = ns.DayTime(day)
    return ("%s %d"):format(date("%b", t), tonumber(date("%d", t)))
end

function ns.DayDate(day)                  -- "Nov 4, 2026"
    if not day then return "unknown date" end
    local t = ns.DayTime(day)
    return ("%s %d, %s"):format(date("%b", t), tonumber(date("%d", t)), date("%Y", t))
end

-- Time of day, following the game clock's 12/24-hour setting
local function Use24Hour()
    local get = (C_CVar and C_CVar.GetCVarBool) or rawget(_G, "GetCVarBool")   -- RETEST
    local v = get and ns.SafeCall(get, "timeMgrUseMilitaryTime")
    if v == nil or ns.IsSecret(v) then return true end
    return v and true or false
end

function ns.TimeLabel(t)                  -- "14:30" or "2:30 PM"
    t = ns.Num(t)
    if not t then return "?" end
    if Use24Hour() then return date("%H:%M", t) end
    local h = tonumber(date("%H", t))
    local suffix = h >= 12 and "PM" or "AM"
    h = h % 12
    if h == 0 then h = 12 end
    return ("%d:%s %s"):format(h, date("%M", t), suffix)
end

function ns.WhenLabel(t)                  -- "Mon 2:30 PM"
    t = ns.Num(t)
    if not t then return "?" end
    return ("%s %s"):format(date("%a", t), ns.TimeLabel(t))
end

function ns.Ago(t)
    t = ns.Num(t)
    if not t or t <= 0 then return "never" end
    local d = time() - t
    if d < 60 then return "just now" end
    if d < 3600 then local m = floor(d / 60); return m == 1 and "1 minute ago" or (m .. " minutes ago") end
    if d < 86400 then local h = floor(d / 3600); return h == 1 and "1 hour ago" or (h .. " hours ago") end
    local days = floor(d / 86400)
    return days == 1 and "yesterday" or (days .. " days ago")
end

-------------------------------------------------------------------------------
-- SavedVariables: created in ADDON_LOADED (never at file scope), merged onto defaults
-------------------------------------------------------------------------------
ns.DEFAULTS = {
    schema   = 1,
    settings = {
        autoRecord  = true,       -- record after auction house scans
        compress    = true,       -- compress sealed blocks when useful
        keepDays    = 0,          -- 0 = keep everything
        announce    = true,       -- one chat line after a recording that added prices
        recordScans = true,       -- keep every Auctionator scan (prices by time of day)
        keepScanDays = 14,        -- how long scan detail is kept (7, 14 or 30)
        useScans    = true,       -- ranges up to 7 days show every scan when there is scan detail
        recordBooks = true,       -- Ledger tab: record auction house sales, purchases and deposits
        booksPeriod = "month",    -- day | week | month | quarter | year
        booksScope  = "house",    -- house (the auction house shown) | char (this character) | all
        range       = 30,         -- graph range in days, 0 = all
        showQty     = true,
        showBand    = true,
        sort        = "name",     -- name | price | change | profit | deprofit | days
        groupByType = true,
        searchTooltips = true,    -- search item tooltips (stats, effects, set bonuses), not just names
        recentOnly  = false,
        multiDay    = false,
        lastTab     = "ledger",
    },
    collapsed   = {},             -- [item type name] = true
    minimap     = { hide = false },
    positions   = {},
    names       = {},             -- [itemID or "p:species"] = quality digit .. name
    namesLocale = "",
    realms      = {},             -- [auction house key, e.g. "US-PvE-Alliance", or an old realm key] = { items = ..., ... }
    houses      = {},             -- [auction house key] = { seen, aKey = Auctionator's list now, aKeys = every list it used }
    catchUp     = 0,              -- 1 once the 0.2.9 one-time re-read of Auctionator's lists has run
    suffixKeys  = 0,              -- 2 once history under Auctionator 350's label keys moved to numbered keys
    books       = { tx = {}, seen = {} },   -- Ledger tab: sales, purchases, deposits; mail already counted
    characters  = {},             -- [UnitGUID("player")] = { name, ah, seen } for the Ledger tab
}

local function Copy(v)
    if type(v) ~= "table" then return v end
    local t = {}
    for k, x in pairs(v) do t[k] = Copy(x) end
    return t
end
ns.Copy = Copy

-- Fills in anything missing (or of the wrong type) from the defaults,
-- keeps everything the player already has.
local function MergeDefaults(dst, defaults)
    for k, v in pairs(defaults) do
        if dst[k] == nil or type(dst[k]) ~= type(v) then
            dst[k] = Copy(v)
        elseif type(v) == "table" then
            MergeDefaults(dst[k], v)
        end
    end
    return dst
end

-- Unpacks a store saved by PackForSave. Entries an older version recorded
-- unpacked in the meantime are merged in, not overwritten.
local function UnpackInto(t, field, packedField, compress, openFrom)
    local packed = t[packedField]
    if type(packed) ~= "table" then return 0, 0 end
    local Codec = ns.Codec
    local items, n, bad = Codec.UnpackStore(packed)
    if type(t[field]) == "table" then
        for k, v in pairs(t[field]) do
            if type(k) == "string" and type(v) == "string" then
                local old = items[k]
                if old then
                    local L = Codec.Decode(v)
                    items[k] = Codec.Merge(old, L, (Codec.Summary(v)), compress, openFrom) or old
                else
                    items[k] = v
                end
            end
        end
    end
    t[field], t[packedField] = items, nil
    return n, bad
end

function ML:InitDB()
    -- nothing saved: a first install, or a saved file the game couldn't load
    local fresh = type(MendeLedgerDB) ~= "table"
    if fresh then MendeLedgerDB = {} end
    local db = MergeDefaults(MendeLedgerDB, ns.DEFAULTS)

    -- histories are packed into a few large strings in the saved file
    local damaged = 0
    for _, r in pairs(db.realms) do
        if type(r) == "table" then
            local _, bad = UnpackInto(r, "items", "packed", db.settings.compress, ns.Today())
            damaged = damaged + bad
            if type(r.scans) == "table" then
                _, bad = UnpackInto(r.scans, "items", "packed", db.settings.compress, nil)
                damaged = damaged + bad
            end
        end
    end
    self.damagedChunks = damaged

    for key, r in pairs(db.realms) do
        if type(key) ~= "string" or type(r) ~= "table" then
            db.realms[key] = nil
        else
            if type(r.items) ~= "table" then r.items = {} end
            for k, s in pairs(r.items) do
                if type(k) ~= "string" or type(s) ~= "string" then r.items[k] = nil end
            end
            r.settled = ns.Num(r.settled)
            local sc = r.scans
            if sc ~= nil and type(sc) ~= "table" then
                r.scans = nil
            elseif sc then
                for _, field in ipairs({ "log", "count", "full", "items" }) do
                    if type(sc[field]) ~= "table" then sc[field] = {} end
                end
                for k, v in pairs(sc.items) do
                    if type(k) ~= "string" or type(v) ~= "string" then sc.items[k] = nil end
                end
                sc.seq = ns.Num(sc.seq) or 0
                for id in pairs(sc.log) do
                    if type(id) == "number" and id > sc.seq then sc.seq = id end
                end
                sc.lastFull = ns.Num(sc.lastFull) or 0
            end
        end
    end
    for k, v in pairs(db.names) do
        if type(v) ~= "string" then db.names[k] = nil end
    end
    -- Ledger tab records: drop anything malformed
    local books = db.books
    if type(books.tx) ~= "table" then books.tx = {} end
    if type(books.seen) ~= "table" then books.seen = {} end
    for i = #books.tx, 1, -1 do
        local r = books.tx[i]
        if type(r) ~= "table" or type(r.t) ~= "number" or (r.k ~= "sale" and r.k ~= "buy" and r.k ~= "deposit") then table.remove(books.tx, i) end
    end
    for i = #books.seen, 1, -1 do
        local m = books.seen[i]
        if type(m) ~= "table" or type(m.s) ~= "string" or type(m.t) ~= "number" then table.remove(books.seen, i) end
    end
    for k, c in pairs(db.characters) do
        if type(k) ~= "string" or type(c) ~= "table" then db.characters[k] = nil end
    end
    for k, h in pairs(db.houses) do
        if type(k) ~= "string" or type(h) ~= "table" then db.houses[k] = nil
        else
            if h.aKey ~= nil and type(h.aKey) ~= "string" then h.aKey = nil end
            if type(h.aKeys) ~= "table" then h.aKeys = {} end
            if h.aKey then h.aKeys[h.aKey] = true end      -- 0.2.7 kept only the latest
        end
    end
    -- item names are cached in the client's language; start over if it changed
    local locale = GetLocale and ns.Text(GetLocale()) or ""
    if db.namesLocale ~= locale then
        wipe(db.names)
        db.namesLocale = locale
    end
    self.db = db
    -- Auctionator decides which day it is when it loads and keeps writing to
    -- that day all session, even past midnight; recording uses this to know
    -- which days are final
    self.sessionDay = ns.Today()

    -- per character (a separate file from the account-wide one): the auction
    -- house this character's prices are filed under, and how much history the
    -- account file held at the last logout, to notice a file that didn't load
    if type(MendeLedgerCharDB) ~= "table" then MendeLedgerCharDB = {} end
    local char = MendeLedgerCharDB
    if type(char.lastSave) ~= "table" or type(char.lastSave.items) ~= "number" then char.lastSave = nil end
    if fresh and char.lastSave and char.lastSave.items > 0 then self.lostSave = char.lastSave end
    -- char.realm was written by 0.2.6; it's only read to move that history (never written)
    if char.realm ~= nil and (type(char.realm) ~= "string" or char.realm == "") then char.realm = nil end
    if char.ah ~= nil and (type(char.ah) ~= "string" or char.ah == "") then char.ah = nil end
    self.charDB = char
end

-------------------------------------------------------------------------------
-- One event frame, one handler table keyed by event name
-------------------------------------------------------------------------------
local events = CreateFrame("Frame")
local handlers = {}
ns.eventOK = {}

-- Registers (or replaces) the handler for an event. Unknown events are
-- reported by the probe instead of breaking the load.
function ns.On(event, fn)
    handlers[event] = fn
    local ok = pcall(events.RegisterEvent, events, event)
    ns.eventOK[event] = ok
    return ok
end

events:SetScript("OnEvent", function(_, event, ...)
    local h = handlers[event]
    if h and (event == "ADDON_LOADED" or ML.db) then h(...) end
end)

-------------------------------------------------------------------------------
-- Out-of-combat queue: anything touching a protected frame (the Blizzard
-- Settings panel is the only one MendeLedger touches) waits for combat to end
-------------------------------------------------------------------------------
local combatQueue, combatOrder = {}, {}

function ns.AfterCombat(key, fn)
    if not InCombatLockdown() then
        fn()
        return true
    end
    if not combatQueue[key] then combatOrder[#combatOrder + 1] = key end
    combatQueue[key] = fn
    return false
end

local function FlushCombatQueue()
    local order = combatOrder
    combatOrder = {}
    for _, key in ipairs(order) do
        local fn = combatQueue[key]
        combatQueue[key] = nil
        if fn then
            local ok, err = pcall(fn)
            if not ok then ns.Print("|cffff4040error:|r " .. tostring(err)) end
        end
    end
end

-------------------------------------------------------------------------------
-- Background jobs: recording, indexing, repacking and pruning run in small
-- slices (C_Timer, not OnUpdate) and pause during combat. Each slice is a share
-- of the time since the previous frame, so the work never takes more than about
-- a tenth of the frame (a quarter for work the player is waiting on, such as
-- filling the list), whatever the frame rate. A job with foreground = true gets
-- the larger share.
-- A job is { name = "...", Step = function(job, deadline) return done end,
--            OnDone = function(job) end, Progress = function(job) return done, total end }
-------------------------------------------------------------------------------
local jobs, pumping = {}, false
local SHARE_BACKGROUND, SHARE_FOREGROUND = 0.10, 0.25
local MIN_MS, MAX_MS = 0.5, 4
local lastPumpAt
local clock = debugprofilestop                                -- RETEST
    or function() return (GetTimePreciseSec and GetTimePreciseSec() or GetTime()) * 1000 end
ns.Clock = clock

local Pump
local function Schedule()
    if pumping then return end
    pumping = true
    C_Timer.After(0, Pump)
end

Pump = function()
    pumping = false
    if #jobs == 0 then lastPumpAt = nil return end
    if InCombatLockdown() then
        lastPumpAt = nil
        ns.AfterCombat("jobs", Schedule)
        return
    end
    local now = GetTime()                                         -- the time this frame started
    local frameMs = lastPumpAt and (now - lastPumpAt) * 1000 or 16
    lastPumpAt = now
    local share = jobs[1].foreground and SHARE_FOREGROUND or SHARE_BACKGROUND
    local deadline = clock() + math.max(MIN_MS, math.min(MAX_MS, frameMs * share))
    repeat
        local job = jobs[1]
        local ok, done = pcall(job.Step, job, deadline)
        if not ok then
            ns.Print(("|cffff4040error|r while %s: %s"):format(job.label or job.name, tostring(done)))
            job.failed, done = true, true
        end
        if done then
            table.remove(jobs, 1)
            if job.OnDone then
                local ok2, err = pcall(job.OnDone, job)
                if not ok2 then ns.Print("|cffff4040error:|r " .. tostring(err)) end
            end
        end
    until #jobs == 0 or clock() >= deadline
    if ML.OnJobProgress then ML:OnJobProgress() end
    if #jobs > 0 then Schedule() end
end

function ns.StartJob(job)
    jobs[#jobs + 1] = job
    Schedule()
    return job
end

function ns.FindJob(name)
    for _, job in ipairs(jobs) do
        if job.name == name then return job end
    end
    return nil
end

function ns.CurrentJob()
    return jobs[1]
end

-------------------------------------------------------------------------------
-- Capability probe (/mendel probe and the Options tab). Nothing here picks a
-- code path from the project ID; each feature checks the API it needs.
-------------------------------------------------------------------------------
function ns.Probe()
    local out = {}
    local function Add(label, ok, detail) out[#out + 1] = { label = label, ok = ok and true or false, detail = detail } end

    local build, _, _, iface = GetBuildInfo()                  -- RETEST
    iface, build = ns.Num(iface), ns.Text(build)
    local proj = ns.Num(rawget(_G, "WOW_PROJECT_ID"))          -- RETEST: shown only, never used to choose behaviour
    local projName = "?"
    if proj then
        if proj == rawget(_G, "WOW_PROJECT_CAMELOT") then projName = "Forever"
        elseif proj == rawget(_G, "WOW_PROJECT_MAINLINE") then projName = "Mainline"
        elseif proj == rawget(_G, "WOW_PROJECT_CLASSIC") then projName = "Classic" end
    end
    Add("Interface", iface == ML.TESTED_INTERFACE,
        ("%s (build %s; written for %d); project %s = %s"):format(tostring(iface or "?"), build or "?", ML.TESTED_INTERFACE, tostring(proj or "?"), projName))

    local LC = LibStub and LibStub("LibCompress", true)
    Add("Deflate compression", LC and LC.HasZlibCodecs and LC:HasZlibCodecs(),
        "C_EncodingUtil through LibCompress r87")               -- RETEST
    Add("Graph lines", UIParent and UIParent.CreateLine ~= nil, "Frame:CreateLine")   -- RETEST
    Add("Item data", C_Item and C_Item.GetItemInfoInstant and C_Item.GetItemNameByID and C_Item.RequestLoadItemDataByID and ns.eventOK.ITEM_DATA_LOAD_RESULT,
        "C_Item.GetItemInfoInstant, GetItemNameByID, RequestLoadItemDataByID + ITEM_DATA_LOAD_RESULT")   -- RETEST
    local invoices = type(rawget(_G, "GetInboxInvoiceInfo")) == "function"
    Add("Mail invoices", invoices and ns.eventOK.MAIL_INBOX_UPDATE,
        invoices and "GetInboxInvoiceInfo + MAIL_INBOX_UPDATE: sales and purchases from mail"
        or "GetInboxInvoiceInfo missing: sales read from mail subjects and gold; purchases not recorded")   -- RETEST
    local AH = rawget(_G, "C_AuctionHouse")
    local postsOK = type(AH) == "table" and AH.PostItem and AH.CalculateItemDeposit
    Add("Deposits", postsOK, postsOK and ("recorded when you post an auction%s"):format(
        ns.eventOK.AUCTION_HOUSE_AUCTION_CREATED and "" or " (AUCTION_HOUSE_AUCTION_CREATED missing: counted at posting)")
        or "C_AuctionHouse.PostItem or CalculateItemDeposit missing: not recorded")   -- RETEST
    Add("Secret values", true, issecretvalue and "issecretvalue present: guards active" or "issecretvalue absent: guards idle")
    Add("Tooltip search", true, (C_TooltipInfo and C_TooltipInfo.GetItemByID) and "reads tooltips with C_TooltipInfo.GetItemByID"
        or "C_TooltipInfo missing: reads tooltips with a hidden tooltip")
    Add("Scan events", ns.eventOK.AUCTION_HOUSE_CLOSED,
        ns.eventOK.REPLICATE_ITEM_LIST_UPDATE and "AUCTION_HOUSE_CLOSED, REPLICATE_ITEM_LIST_UPDATE" or "AUCTION_HOUSE_CLOSED only")
    if ns.Ledger and ns.Ledger.SourceProbe then ns.Ledger:SourceProbe(Add) end
    return out
end

function ML:PrintProbe()
    ns.Print("client check:")
    for _, r in ipairs(ns.Probe()) do
        print(("  %s  %s  |cff9c8d70%s|r"):format(r.ok and "|cff40ff40OK|r" or "|cffff6040--|r", r.label, r.detail or ""))
    end
end

-------------------------------------------------------------------------------
-- /mendel
-------------------------------------------------------------------------------
local HELP = {
    { "/mendel", "open / close the window" },
    { "/mendel log", "open the Log tab (price history)" },
    { "/mendel ledger", "open the Ledger tab (your auction house sales and purchases)" },
    { "/mendel <text>", "open the window and search (names, types, stats, effects, set bonuses or an item ID)" },
    { "/mendel record", "record Auctionator's prices now" },
    { "/mendel import", "record everything Auctionator has prices for" },
    { "/mendel houses", "list the auction houses in the ledger" },
    { "/mendel house <name>", "show another auction house's history" },
    { "/mendel use <name>", "record this character into an auction house (only if MendeLedger can't tell which)" },
    { "/mendel keep <days | forever>", "how long to keep history (e.g. /mendel keep 365)" },
    { "/mendel compress on | off", "compress sealed history (when it saves 10% or more)" },
    { "/mendel scans on | off", "keep every Auctionator scan, for prices by time of day" },
    { "/mendel keepscans <7 | 14 | 30>", "how many days of scan detail to keep" },
    { "/mendel repack", "re-store sealed history to match the compression setting" },
    { "/mendel stats", "storage used by the ledger" },
    { "/mendel minimap", "show / hide the minimap button" },
    { "/mendel options", "open the Options tab" },
    { "/mendel reset", "move the window back to the middle of the screen" },
    { "/mendel probe", "check which game features this client provides" },
    { "/mendel forget", "forget the history of the auction house being shown (asks first)" },
}

function ML:PrintHelp()
    ns.Print("commands:")
    for _, line in ipairs(HELP) do
        print(("  |cffffd100%s|r  %s"):format(line[1], line[2]))
    end
end

local commands = {}
commands[""] = function() ML:Toggle() end
commands.help = function() ML:PrintHelp() end
commands["?"] = commands.help
commands.record = function() ns.Ledger:RecordNow("command", false) end
commands.now = commands.record
commands.scan = commands.record
commands.import = function() ns.Ledger:ImportAll() end
commands.repack = function() ns.Ledger:Repack(false) end
commands.stats = function() ns.Ledger:PrintStats() end
commands.probe = function() ML:PrintProbe() end
commands.options = function() ML:Open("options") end
commands.log = function() ML:Open("log") end
commands.ledger = function() ML:Open("books") end
commands.config = commands.options
commands.forget = function() ML:ConfirmForget(ns.Ledger:ShownRealm()) end
commands.reset = function()
    ML.db.positions.main = nil
    if ML.frame then ML:PlaceMainFrame() end
    ns.Print("window moved back to the middle of the screen.")
end
commands.minimap = function()
    local show = ML.db.minimap.hide and true or false
    ML:SetMinimapButtonShown(show)
    ns.Print("minimap button " .. (show and "shown." or "hidden. Type /mendel minimap to show it again."))
end
commands.compress = function(rest)
    rest = rest:lower()
    if rest ~= "on" and rest ~= "off" then
        ns.Print("compression is " .. (ML.db.settings.compress and "on" or "off") .. ". Use /mendel compress on or off.")
        return
    end
    ML:SetCompress(rest == "on")
end
commands.scans = function(rest)
    rest = rest:lower()
    if rest ~= "on" and rest ~= "off" then
        ns.Print("scan detail is " .. (ML.db.settings.recordScans and "on" or "off") .. ". Use /mendel scans on or off.")
        return
    end
    ML:SetRecordScans(rest == "on")
end
commands.keepscans = function(rest)
    local days = tonumber(rest)
    if days ~= 7 and days ~= 14 and days ~= 30 then
        ns.Print("use /mendel keepscans 7, 14 or 30.")
        return
    end
    ML:SetKeepScanDays(days)
end
commands.keep = function(rest)
    rest = rest:lower()
    local days = (rest == "forever" or rest == "all" or rest == "0") and 0 or tonumber(rest)
    if not days or days < 0 or (days > 0 and days < 30) then
        ns.Print("use /mendel keep forever, or a number of days (30 or more).")
        return
    end
    ML:SetKeepDays(floor(days))
end
commands.houses = function()
    local list = ns.Ledger:RealmList()
    if #list == 0 then ns.Print("the ledger is empty. Scan the auction house with Auctionator first.") return end
    ns.Print("auction houses in the ledger:")
    for _, r in ipairs(list) do
        print(("  |cffffd100%s|r%s  %s items, last recorded %s"):format(r.name,
            r.old and (r.merged and "  (old realm, history moved)" or "  (old realm)") or "", ns.Commas(r.items), ns.Ago(r.lastRecord)))
    end
end
commands.use = function(rest)
    if rest == "" then
        local key = ns.Ledger:CurrentRealmKey()
        ns.Print(key and ("this character's prices are recorded into %s."):format(ns.Ledger:RealmName(key))
            or "MendeLedger can't tell which auction house this character uses. Type /mendel use <name>; /mendel houses lists the ones it has.")
        return
    end
    ns.Ledger:SetCharacterHouse(rest)
end
commands.thisrealm = commands.use                -- older name
commands.realms = commands.houses           -- older name
commands.house = function(rest)
    local key = ns.Ledger:FindRealm(rest)
    if not key then ns.Print("nothing in the ledger matches \"" .. rest .. "\". Try /mendel houses.") return end
    ML:ShowRealm(key)
    ML:Open("log")
end
commands.realm = commands.house             -- older name

SLASH_MENDELEDGER1 = "/mendel"
SLASH_MENDELEDGER2 = "/mendeledger"
SlashCmdList["MENDELEDGER"] = function(msg)
    if not ML.db then return end
    msg = ns.Trim(msg or "")
    local cmd, rest = msg:match("^(%S*)%s*(.-)$")
    local fn = commands[(cmd or ""):lower()]
    if fn then
        fn(ns.Trim(rest or ""))
    else
        ML:OpenSearch(msg)
    end
end

-------------------------------------------------------------------------------
-- Load
-------------------------------------------------------------------------------
ns.On("ADDON_LOADED", function(name)
    if name ~= addonName then return end
    ML:InitDB()
    events:UnregisterEvent("ADDON_LOADED")
end)

-- Each startup step is isolated, so a problem in one (say the minimap button
-- on a new build) can never stop recording.
local function Step(what, fn)
    local ok, err = pcall(fn)
    if not ok then ns.Print(("|cffff4040%s failed:|r %s"):format(what, tostring(err))) end
end

-- Before the game writes the saved file: pack every store (see
-- Codec.PackStore), and note in this character's own file how much history
-- the account file holds, so a file that later fails to load is noticed.
function ML:PackForSave()
    local db = self.db
    if not db then return end
    local items = 0
    for _, r in pairs(db.realms) do
        if type(r) == "table" and type(r.items) == "table" then
            local ok, chunks, n = pcall(ns.Codec.PackStore, r.items)
            if ok then r.packed, r.items = chunks, nil; items = items + n end
        end
        if type(r) == "table" and type(r.scans) == "table" and type(r.scans.items) == "table" then
            local ok, chunks = pcall(ns.Codec.PackStore, r.scans.items)
            if ok then r.scans.packed, r.scans.items = chunks, nil end
        end
    end
    if self.charDB and items > 0 then
        self.charDB.lastSave = { items = items, at = time(), version = ML.VERSION }
    end
end
ns.On("PLAYER_LOGOUT", function()
    local ok, err = pcall(ML.PackForSave, ML)
    if not ok then print("MendeLedger: couldn't pack history for saving: " .. tostring(err)) end
end)

-- The account file arrived empty although this character saw it full: the
-- game couldn't load it. Say so plainly, while the file can still be copied.
function ML:WarnLostSave()
    local lost = self.lostSave
    if not lost then return end
    local when = lost.at and date("%B %d", lost.at) or "your last logout"
    local lines = {
        ("|cffff4040MendeLedger: your saved history didn't load.|r When this character last logged out (%s) it held %s items; the game gave MendeLedger nothing this time, so the file is damaged or couldn't be read."):format(when, ns.Commas(lost.items)),
        "To keep a chance of getting it back, |cffffd100don't log out or /reload yet|r. Alt-Tab and copy |cffffd100World of Warcraft\\_forever_\\WTF\\Account\\<your account>\\SavedVariables\\MendeLedger.lua|r (and MendeLedger.lua.bak, if there is one) somewhere safe. Logging out replaces it.",
    }
    for _, l in ipairs(lines) do print(l) end
    if StaticPopupDialogs and StaticPopup_Show then
        StaticPopupDialogs.MENDELEDGER_LOST = {
            text = "MendeLedger's saved history didn't load (it held %s items).\n\nBefore you log out or reload, copy\nWTF\\Account\\<your account>\\SavedVariables\\MendeLedger.lua\nsomewhere safe: logging out replaces it.",
            button1 = OKAY or "OK", timeout = 0, whileDead = true, hideOnEscape = true,
        }
        StaticPopup_Show("MENDELEDGER_LOST", ns.Commas(lost.items))
    end
end

ns.On("PLAYER_LOGIN", function()
    if ML.lostSave then Step("lost-history warning", function() ML:WarnLostSave() end) end
    if ns.Ledger then Step("recording setup", function() ns.Ledger:OnLogin() end) end
    if ns.Books then Step("Ledger tab setup", function() ns.Books:OnLogin() end) end
    if ML.InitUI then ML:InitUI(Step) end
    print(("|cffe6b422MendeLedger %s|r loaded  —  /mendel to browse Auctionator price history"):format(ML.VERSION))
    local iface = ns.Num((select(4, GetBuildInfo())))           -- RETEST
    if iface and iface ~= ML.TESTED_INTERFACE then
        ns.Print(("this client reports interface %d; MendeLedger was written for %d. Type /mendel probe to check what still works."):format(iface, ML.TESTED_INTERFACE))
    end
end)

ns.On("PLAYER_REGEN_ENABLED", FlushCombatQueue)
