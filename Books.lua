local addonName, ns = ...
-- Books.lua
-- The records behind the Ledger tab: auction house sales, purchases and
-- deposits, each with item, quantity, price and time, totalled by day, week,
-- month, quarter and year.
--
-- Where the records come from (all read only: MendeLedger never takes mail,
-- gold or items, and never buys or posts anything):
--   * Sales: "Auction successful" mail. While the mailbox is open, each mail is
--     checked with GetInboxInvoiceInfo; a seller invoice gives the item,
--     quantity, sale price, the auction house's cut and the deposit returned,
--     and the mail's gold is what was received.
--   * Purchases, of items and commodities alike: "Auction won" mail. On WoW
--     Forever every purchase is mailed, one mail per purchase even from
--     several sellers ("Sold By: Multiple Sellers"). A buyer invoice gives the
--     item and the price paid; the item ID comes from the attachments. The
--     quantity is the invoice's count, else the stack size after the name
--     ("Raw Longjaw Mud Snapper (100)"), else the attachments.
--   * Deposits: when an auction is posted (PostItem / PostCommodity, with
--     CalculateItemDeposit / CalculateCommodityDeposit), counted once the
--     auction exists (AUCTION_HOUSE_AUCTION_CREATED).
-- Mail has no ID, so a mail already counted is recognised by its invoice
-- details and its arrival time (worked out from daysLeft), matched one to one:
-- two identical sales are both counted, and no mail is counted twice. The
-- mailbox is read on every MAIL_INBOX_UPDATE, before any mail can be taken.
--
-- Records live in MendeLedgerDB.books.tx: { t = time, k = "sale" | "buy" |
-- "deposit", h = auction house, ch = character (UnitGUID("player"), used whole
-- as a key, never parsed), id = itemID or nil, n = item name, q = quantity,
-- g = price (sale price, price paid, or deposit), c = AH cut, d = deposit
-- returned, m = gold received, src = "mail" (sales, purchases) or "ah"
-- (deposits) }.

local ML, Ledger = ns.ML, ns.Ledger
local Num, Text = ns.Num, ns.Text
local floor = math.floor

local Books = {}
ns.Books = Books

local MAIL_DAYS = 30            -- auction house mail stays 30 days
local MATCH_SECONDS = 600       -- the same mail's arrival works out within this on every check
local SEEN_DAYS = 40
local CREATED_WAIT = 60         -- seconds a post waits for AUCTION_HOUSE_AUCTION_CREATED

local function DB() return ML.db.books end

-------------------------------------------------------------------------------
-- Who and where
-------------------------------------------------------------------------------
-- The character key: UnitGUID("player") as a whole string (the guidelines'
-- choice for account-wide tables of characters; its stability across
-- sessions on Forever is not yet verified, so names are stored beside it)
function Books:Character()
    local guid = Text((ns.SafeCall(rawget(_G, "UnitGUID"), "player")))
    if not guid then return nil end
    local chars = ML.db.characters
    local c = chars[guid]
    if not c then c = {}; chars[guid] = c end
    local name = Text((ns.SafeCall(rawget(_G, "UnitName"), "player")))   -- names can be secret: then left unset
    if name then c.name = name end
    c.ah = Ledger:CurrentRealmKey() or c.ah
    c.seen = time()
    return guid
end

function Books:CharacterName(guid)
    local c = guid and ML.db.characters[guid]
    return (c and Text(c.name)) or "a character"
end

-------------------------------------------------------------------------------
-- Items
-------------------------------------------------------------------------------
local function ItemIDFromLocation(loc)
    if loc == nil then return nil end
    local id = C_Item and C_Item.GetItemID and Num((ns.SafeCall(C_Item.GetItemID, loc)))      -- RETEST
    if id then return id end
    local link = C_Item and C_Item.GetItemLink and Text((ns.SafeCall(C_Item.GetItemLink, loc)))
    return link and tonumber(link:match("item:(%d+)")) or nil
end

-- item name -> ID, from MendeLedger's name cache (random-suffix names such as
-- "Ivy Orb of the Bear" fall back to the base name)
local byName, byNameCount = nil, -1
function Books:ItemIDByName(name)
    name = Text(name)
    if not name then return nil end
    local names = ML.db.names
    local n = 0
    for _ in pairs(names) do n = n + 1 end
    if not byName or n ~= byNameCount then
        byName, byNameCount = {}, n
        for id, v in pairs(names) do
            if type(id) == "number" and type(v) == "string" then byName[v:sub(2):lower()] = id end
        end
    end
    local lower = name:lower()
    if byName[lower] then return byName[lower] end
    local base = lower:match("^(.-) of .+$")
    if base and byName[base] then return byName[base] end
    -- the game knows items it has cached by name
    local getInstant = C_Item and C_Item.GetItemInfoInstant                                     -- RETEST
    local id = getInstant and Num((ns.SafeCall(getInstant, name)))
    if not id and base then id = getInstant and Num((ns.SafeCall(getInstant, name:match("^(.-) of .+$")))) end
    return id
end

function Books:ItemName(id)
    return id and Ledger:ItemName(id) or nil
end

-------------------------------------------------------------------------------
-- Recording
-------------------------------------------------------------------------------
function Books:Add(r)
    if not ML.db.settings.recordBooks then return nil end
    r.t = r.t or time()
    r.ch = r.ch or self:Character()
    r.h = r.h or Ledger:CurrentRealmKey()
    local tx = DB().tx
    tx[#tx + 1] = r
    self.version = (self.version or 0) + 1
    ML:RequestUIRefresh(nil, true)
    return r
end

-------------------------------------------------------------------------------
-- Mail
-------------------------------------------------------------------------------
-- "Auction successful: %s" -> a Lua pattern capturing the item name
local function SubjectPattern(fmt)
    fmt = Text(fmt)
    if not fmt then return nil end
    local p = fmt:gsub("([%(%)%.%+%-%*%?%[%]%^%$])", "%%%1")
    p = p:gsub("%%s", "(.+)")
    return "^" .. p .. "$"
end
Books.SubjectPattern = SubjectPattern

-- Auction mail names a stack with its size: "Raw Longjaw Mud Snapper (100)"
-- in the subject and the invoice text. The name without it, and the size.
local function SplitCount(name)
    if type(name) ~= "string" then return name, nil end
    local base, n = name:match("^(.-) %((%d+)%)$")
    if base and base ~= "" then return base, tonumber(n) end
    return name, nil
end
Books.SplitCount = SplitCount

-- The item ID and quantity of a mail's attachments (GetInboxItem: name,
-- itemID, texture, count, ...; GetInboxItemLink as a fallback). nil, 0 once
-- they've been taken.
local function Attachments(i)
    local getItem = rawget(_G, "GetInboxItem")                                                 -- RETEST
    local getLink = rawget(_G, "GetInboxItemLink")
    local slots = Num(rawget(_G, "ATTACHMENTS_MAX_RECEIVE")) or 16
    local id, total = nil, 0
    for a = 1, slots do
        local itemID, count
        if getItem then
            local r = { ns.SafeCall(getItem, i, a) }
            itemID, count = Num(r[2]), Num(r[4])
        end
        if not itemID and getLink then
            local link = Text((ns.SafeCall(getLink, i, a)))
            itemID = link and tonumber(link:match("item:(%d+)")) or nil
        end
        if itemID then
            id = id or itemID
            if itemID == id then total = total + (count or 1) end
        end
    end
    return id, total
end
Books.Attachments = Attachments

-- One pass over the open mailbox: every auction invoice not seen before
-- becomes a record. Returns the number of new records.
function Books:ScanMail()
    if not ML.db.settings.recordBooks then return 0 end
    local numItems = GetInboxNumItems and Num((ns.SafeCall(GetInboxNumItems)))                 -- RETEST
    if not numItems or numItems <= 0 then return 0 end
    local hasInvoices = type(rawget(_G, "GetInboxInvoiceInfo")) == "function"                   -- RETEST
    local soldPattern = not hasInvoices and SubjectPattern(rawget(_G, "AUCTION_SOLD_MAIL_SUBJECT")) or nil
    local now = time()
    local found = {}
    for i = 1, numItems do
        local h = { ns.SafeCall(GetInboxHeaderInfo, i) }                                          -- RETEST
        local subject, money, daysLeft = Text(h[4]), Num(h[5]) or 0, Num(h[7])
        if daysLeft then
            local arrival = floor(now - (MAIL_DAYS - daysLeft) * 86400)
            if hasInvoices then
                local inv = { ns.SafeCall(GetInboxInvoiceInfo, i) }
                local kind = Text(inv[1])
                if kind == "seller" or kind == "buyer" then
                    local name = Text(inv[2])
                    local bid, deposit, cut = Num(inv[4]) or 0, Num(inv[6]) or 0, Num(inv[7]) or 0
                    local invCount = Num(inv[11])
                    -- the quantity: the invoice's count, else the "(100)" after the name
                    -- (in the invoice or the subject), else the attachments, else 1.
                    -- A purchase from several sellers comes as one mail.
                    local _, nameCount = SplitCount(name)
                    if not nameCount and subject then nameCount = tonumber(subject:match("%((%d+)%)$")) end
                    local count = invCount or nameCount
                    local id
                    if kind == "buyer" then
                        local aid, acount = Attachments(i)
                        id = aid
                        if not count and acount > 0 then count = acount end
                    end
                    count = count or 1
                    found[#found + 1] = {
                        -- only invoice details, so the mail is recognised after its items are taken
                        sig = table.concat({ kind, name or "?", invCount or 1, bid, deposit, cut }, "|"),
                        arrival = arrival, kind = kind, name = name, id = id, count = count,
                        bid = bid, deposit = deposit, cut = cut, money = money,
                    }
                end
            elseif soldPattern and subject then
                -- no invoices on this client: the subject and the gold still give a sale
                local name = subject:match(soldPattern)
                if name and money > 0 then
                    local _, n = SplitCount(name)
                    found[#found + 1] = { sig = "seller|" .. name .. "|" .. money, arrival = arrival, kind = "seller",
                                          name = name, count = n, bid = money, deposit = 0, cut = 0, money = money }
                end
            end
        end
    end
    -- match against mail already counted, one to one
    local seen = DB().seen
    local used = {}
    local added = 0
    for _, m in ipairs(found) do
        local match
        for j, s in ipairs(seen) do
            if not used[j] and s.s == m.sig and math.abs(s.t - m.arrival) <= MATCH_SECONDS then match = j break end
        end
        if match then
            used[match] = true
        else
            seen[#seen + 1] = { s = m.sig, t = m.arrival }
            used[#seen] = true
            if self:FromMail(m) then added = added + 1 end
        end
    end
    -- forget mail older than any mail can be
    for j = #seen, 1, -1 do
        if seen[j].t < now - SEEN_DAYS * 86400 then table.remove(seen, j) end
    end
    return added
end

function Books:FromMail(m)
    local name, nameCount = SplitCount(m.name)                  -- "Iron Ore (100)" -> "Iron Ore", 100
    local count = m.count or nameCount
    local id = m.id or self:ItemIDByName(name)
    if m.kind == "seller" then
        -- the mail's gold is what was received; if it was already taken, work it out
        local received = (m.money and m.money > 0) and m.money or (m.bid - m.cut + m.deposit)
        return self:Add({ t = m.arrival, k = "sale", id = id, n = name, q = count, g = m.bid, c = m.cut,
                          d = m.deposit, m = received, src = "mail" }) ~= nil
    end
    return self:Add({ t = m.arrival, k = "buy", id = id, n = name, q = count, g = m.bid, src = "mail" }) ~= nil
end

-------------------------------------------------------------------------------
-- Deposits, as auctions are posted
-------------------------------------------------------------------------------
local posts = {}                -- posts waiting for AUCTION_HOUSE_AUCTION_CREATED

local function QueuePost(id, quantity, deposit)
    local post = { id = id, q = Num(quantity) or 1, deposit = Num(deposit), at = GetTime() }
    if ns.eventOK.AUCTION_HOUSE_AUCTION_CREATED then
        posts[#posts + 1] = post
    elseif post.deposit and post.deposit > 0 then
        Books:Add({ k = "deposit", id = id, n = Books:ItemName(id), q = post.q, g = post.deposit, src = "ah" })
    end
end

local function OnPostItem(item, duration, quantity)
    local deposit = C_AuctionHouse and ns.SafeCall(C_AuctionHouse.CalculateItemDeposit, item, duration, quantity)   -- RETEST
    QueuePost(ItemIDFromLocation(item), quantity, deposit)
end

local function OnPostCommodity(item, duration, quantity)
    local id = ItemIDFromLocation(item)
    local deposit = id and C_AuctionHouse and ns.SafeCall(C_AuctionHouse.CalculateCommodityDeposit, id, duration, quantity)   -- RETEST
    QueuePost(id, quantity, deposit)
end

local function OnAuctionCreated()
    local now = GetTime()
    while posts[1] and now - posts[1].at > CREATED_WAIT do table.remove(posts, 1) end   -- never confirmed
    local post = table.remove(posts, 1)
    if post and post.deposit and post.deposit > 0 then
        Books:Add({ k = "deposit", id = post.id, n = Books:ItemName(post.id), q = post.q, g = post.deposit, src = "ah" })
    end
end

function Books:Hook()
    if self.hooked or type(C_AuctionHouse) ~= "table" then return end
    self.hooked = true
    local AH = C_AuctionHouse
    if type(AH.PostItem) == "function" then hooksecurefunc(AH, "PostItem", OnPostItem) end         -- RETEST
    if type(AH.PostCommodity) == "function" then hooksecurefunc(AH, "PostCommodity", OnPostCommodity) end
end

-- Versions 0.4.0 and 0.4.1 also recorded commodity purchases at the auction
-- house, on the wrong belief that they skip the mailbox. Every purchase is
-- mailed, so a purchase whose mail didn't match it exactly (one that came in
-- several mails, say) was counted twice. Once: records already matched to
-- their mail become mail records; the rest are removed, since their mail is
-- counted, or will be when the mailbox is next opened.
function Books:MigratePurchases()
    local books = DB()
    if (tonumber(books.v) or 0) >= 2 then return end
    local removed = 0
    for i = #books.tx, 1, -1 do
        local r = books.tx[i]
        if r.k == "buy" and r.src == "ah" then
            if r.mailed then
                r.src, r.mailed = "mail", nil
            else
                table.remove(books.tx, i)
                removed = removed + 1
            end
        end
    end
    books.v = 2
    if removed > 0 then
        self.version = (self.version or 0) + 1
        ns.Print(("purchases are now read only from your mailbox: removed %d purchase%s recorded at the auction house, which your mail also lists. Open your mailbox to bring the Ledger tab up to date."):format(
            removed, removed == 1 and "" or "s"))
    end
    return removed
end

-- Records made before 0.4.3 may have kept a stack size in the item name
-- ("Raw Longjaw Mud Snapper (100)"), without the item ID for sales, and with
-- quantity 1 when the invoice gave none. Once: split the name, look the item
-- up, and take the quantity from the name where it was left at 1.
function Books:RepairStackNames()
    local books = DB()
    if (tonumber(books.v) or 0) >= 3 then return end
    local fixed = 0
    for _, r in ipairs(books.tx) do
        if (r.k == "sale" or r.k == "buy") and type(r.n) == "string" then
            local base, n = SplitCount(r.n)
            if n then
                r.n = base
                if not r.id then r.id = self:ItemIDByName(base) end
                if (r.q == nil or r.q == 1) and n > 1 then r.q = n end
                fixed = fixed + 1
            end
        end
    end
    books.v = 3
    if fixed > 0 then self.version = (self.version or 0) + 1 end
    return fixed
end

function Books:OnLogin()
    self:MigratePurchases()
    self:RepairStackNames()
    self:Character()
    self:Hook()
end

-------------------------------------------------------------------------------
-- Totals by period
-------------------------------------------------------------------------------
Books.PERIODS = { "day", "week", "month", "quarter", "year" }

-- start time, long label and short label of the period a time falls in
function Books.Period(t, kind)
    local d = date("*t", t)
    if kind == "day" then
        local s = time({ year = d.year, month = d.month, day = d.day, hour = 0 })
        return s, ("%s, %s %d, %d"):format(date("%a", s), date("%b", s), d.day, d.year), ("%s %d"):format(date("%b", s), d.day)
    elseif kind == "week" then
        local offset = (d.wday + 5) % 7                -- weeks start on Monday
        local s = time({ year = d.year, month = d.month, day = d.day - offset, hour = 0 })
        local w = date("*t", s)
        return s, ("Week of %s %d, %d"):format(date("%b", s), w.day, w.year), ("%s %d"):format(date("%b", s), w.day)
    elseif kind == "month" then
        local s = time({ year = d.year, month = d.month, day = 1, hour = 0 })
        return s, ("%s %d"):format(date("%B", s), d.year), date("%b", s)
    elseif kind == "quarter" then
        local q = floor((d.month - 1) / 3) + 1
        local s = time({ year = d.year, month = (q - 1) * 3 + 1, day = 1, hour = 0 })
        return s, ("Q%d %d"):format(q, d.year), ("Q%d '%02d"):format(q, d.year % 100)
    end
    local s = time({ year = d.year, month = 1, day = 1, hour = 0 })
    return s, tostring(d.year), tostring(d.year)
end

-- Records in a scope: "house" (the auction house shown), "char" (this
-- character) or "all"
function Books:Records(scope, house)
    local out, me = {}, nil
    if scope == "char" then me = self:Character() end
    for _, r in ipairs(DB().tx) do
        if scope == "all" or (scope == "char" and r.ch == me) or (scope == "house" and r.h == house) then
            out[#out + 1] = r
        end
    end
    table.sort(out, function(a, b) return a.t > b.t end)
    return out
end

local function Totals()
    return { income = 0, gross = 0, cut = 0, returned = 0, purchases = 0, deposits = 0, sold = 0, bought = 0, n = 0, tx = {} }
end

local function AddTo(p, r)
    p.n = p.n + 1
    p.tx[#p.tx + 1] = r
    if r.k == "sale" then
        p.income = p.income + (r.m or 0)
        p.gross = p.gross + (r.g or 0)
        p.cut = p.cut + (r.c or 0)
        p.returned = p.returned + (r.d or 0)
        p.sold = p.sold + (r.q or 1)
    elseif r.k == "buy" then
        p.purchases = p.purchases + (r.g or 0)
        p.bought = p.bought + (r.q or 1)
    elseif r.k == "deposit" then
        p.deposits = p.deposits + (r.g or 0)
    end
end

-- Income is gold received from sales (after the auction house's cut, with
-- returned deposits); spending is purchases plus deposits paid; profit is
-- the difference.
local function Finish(p)
    p.spent = p.purchases + p.deposits
    p.profit = p.income - p.spent
    return p
end

-- Periods of a kind, newest first, each with its totals and records
function Books:Summaries(kind, scope, house)
    local byStart, list = {}, {}
    for _, r in ipairs(self:Records(scope, house)) do
        local start, label, short = Books.Period(r.t, kind)
        local p = byStart[start]
        if not p then
            p = Totals()
            p.start, p.label, p.short = start, label, short
            byStart[start] = p
            list[#list + 1] = p
        end
        AddTo(p, r)
    end
    table.sort(list, function(a, b) return a.start > b.start end)
    for _, p in ipairs(list) do Finish(p) end
    return list
end

-- Totals of the period that contains now
function Books:Current(kind, scope, house)
    local start, label = Books.Period(time(), kind)
    for _, p in ipairs(self:Summaries(kind, scope, house)) do
        if p.start == start then return p end
    end
    local p = Finish(Totals())
    p.start, p.label = start, label
    return p
end

-------------------------------------------------------------------------------
-- Events
-------------------------------------------------------------------------------
-- read at once, every time: purchases are only known from their mail, so the
-- mailbox is read before anything (the player or another addon) can take it
ns.On("MAIL_INBOX_UPDATE", function()                                   -- RETEST
    if ML.db.settings.recordBooks then Books:ScanMail() end
end)
ns.On("AUCTION_HOUSE_AUCTION_CREATED", OnAuctionCreated)               -- RETEST
