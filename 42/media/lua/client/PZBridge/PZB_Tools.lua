-- PZBridge: инструменты, доступные агенту. Каждый инструмент - одна команда моста.
-- Все действия идут через ванильные timed actions и помощники контекстного меню,
-- поэтому игра сама считает время, анимации, вес и условия.

require "PZBridge/PZB_Loops"
require "TimedActions/ISInventoryTransferAction"
require "TimedActions/ISResearchRecipe"
require "TimedActions/ISRemoveSheetAction"
require "TimedActions/ISDeviceBatteryAction"
require "RadioCom/ISRadioAction"

local U = PZBridge.U
local S = PZBridge.S
local P = PZBridge.P
local L = PZBridge.L
local Tool = PZBridge.tool
local T = PZBridge.T

-- door/window -> перевод для окна.
local KIND_KEYS = { door = "UI_PZBridge_Obj_door", window = "UI_PZBridge_Obj_window" }
local function kindName(k)
    local key = KIND_KEYS[tostring(k)]
    if key then return T(key) end
    return tostring(k)
end

---------------------------------------------------------------------------
-- Баррикада: ванильный ISBarricadeAction:isValid проверяет
-- hasEquippedTag(ItemType.HAMMER), а такого поля в 42.22 нет, поэтому
-- проверка всегда проваливается. Наследник проверяет ItemTag.HAMMER.
---------------------------------------------------------------------------

require "TimedActions/ISBarricadeAction"

PZBBarricadeAction = ISBarricadeAction:derive("PZBBarricadeAction")

function PZBBarricadeAction:isValid()
    if not instanceof(self.item, "BarricadeAble") or self.item:getObjectIndex() == -1 then
        return false
    end
    local barricade = self.item:getBarricadeForCharacter(self.character)
    if barricade and not barricade:canAddPlank() then return false end
    if not self.character:hasEquippedTag(ItemTag.HAMMER) then return false end
    if not self.character:hasEquipped("Plank") then return false end
    if self.character:getInventory():getItemCount("Base.Nails", true) < 2 then return false end
    if self.isStarted and P.isDoor(self.item) and self.item:IsOpen() then return false end
    return true
end

function PZBBarricadeAction:new(character, item)
    return ISBarricadeAction.new(self, character, item, false, false)
end

---------------------------------------------------------------------------
-- Помощники
---------------------------------------------------------------------------

local function num(v) return tonumber(v) end

local function pnum(p) return p:getPlayerNum() end

-- Разобрать «что за предмет»: item_id, filter (таблица или строка-категория),
-- fullType, what (число = id, "Base.X" = fullType, иначе подстрока имени).
local function itemSpec(a)
    if a.item_id then return { id = num(a.item_id) } end
    if a.id and num(a.id) then return { id = num(a.id) } end
    if a.filter then
        if type(a.filter) == "string" then return { filter = { category = a.filter } } end
        return { filter = a.filter }
    end
    if a.fullType then return { filter = { fullType = a.fullType } } end
    if a.what then
        local w = tostring(a.what)
        if num(w) then return { id = num(w) } end
        if w == "all" then return { all = true } end
        if string.find(w, ".", 1, true) then return { filter = { fullType = w } } end
        return { filter = { name = w } }
    end
    if a.name then return { filter = { name = a.name } } end
    return nil
end

-- Найти предмет в инвентаре по спецификации.
local function invItem(p, a, pred)
    local spec = itemSpec(a)
    if not spec then return nil, "no item given (item_id, filter, fullType or what)" end
    if spec.id then
        for _, it in ipairs(P.inventoryItems(p)) do
            if U.try(it, "getID") == spec.id then return it end
        end
        return nil, "no item in inventory with id " .. tostring(spec.id)
    end
    for _, it in ipairs(P.inventoryItems(p)) do
        if (not spec.filter or P.matches(it, spec.filter)) and (not pred or pred(it)) then return it end
    end
    return nil, "no matching item in inventory"
end

local function xyz(a, p)
    local x, y, z = num(a.x), num(a.y), num(a.z)
    if z == nil and p then z = math.floor(p:getZ()) end
    return x, y, z
end

local function notBroken(item) return not item:isBroken() end

local function nearestObject(p, radius, test)
    local best, bestD, bestSq
    P.eachSquare(p:getX(), p:getY(), p:getZ(), radius, function(sq)
        local objs = sq:getObjects()
        for i = 0, objs:size() - 1 do
            local o = objs:get(i)
            if test(o, sq) then
                local d = U.dist(sq:getX() + 0.5, sq:getY() + 0.5, p:getX(), p:getY())
                if not bestD or d < bestD then best, bestD, bestSq = o, d, sq end
            end
        end
    end)
    return best, bestSq, bestD
end

local function barricadeCount(o)
    local n = 0
    local b1 = U.try(o, "getBarricadeOnSameSquare")
    local b2 = U.try(o, "getBarricadeOnOppositeSquare")
    if b1 then n = n + (U.try(b1, "getNumPlanks") or 1) end
    if b2 then n = n + (U.try(b2, "getNumPlanks") or 1) end
    return n
end

---------------------------------------------------------------------------
-- Восприятие (query: не меняют мир, не прерывают текущую задачу)
---------------------------------------------------------------------------

Tool("get_state", { kind = "query", fn = function(a, ctx, p)
    return "ok", "state", PZBridge.buildState(p, true)
end })

Tool("get_access", { kind = "query", always = true, fn = function(a, ctx, p)
    return "ok", S.access and "access on" or "access off", { access = S.access }
end })

Tool("scan_zombies", { kind = "query", params = { "radius" }, fn = function(a, ctx, p)
    local r = U.clamp(num(a.radius) or 20, 1, 60)
    local list = P.strip(P.zombies(p, r, false))
    local known = U.array({})
    local now = U.nowMs()
    for _, k in pairs(S.knownZombies) do
        if now - (k.seen_ms or 0) < 180000 then
            local c = U.shallowCopy(k)
            c.age_s = math.floor((now - (k.seen_ms or 0)) / 1000)
            c.dist = U.round(U.dist(k.x, k.y, p:getX(), p:getY()), 1)
            known[#known + 1] = c
        end
    end
    table.sort(known, function(x, y) return x.dist < y.dist end)
    while #known > 50 do table.remove(known) end
    return "ok", #list .. " zombies within " .. r, { zombies = list, known = known, kills = p:getZombieKills() }
end })

Tool("scan_area", { kind = "query", params = { "radius" }, fn = function(a, ctx, p)
    local only = nil
    if type(a.only) == "table" then
        only = {}
        for _, k in ipairs(a.only) do only[k] = true end
    end
    local res = P.scanArea(p, { radius = num(a.radius) or 8, only = only, withItems = a.with_items == true })
    return "ok", "area scanned", res
end })

Tool("find_items", { kind = "query", params = { "filter", "where", "radius" }, fn = function(a, ctx, p)
    local f = a.filter
    if type(f) == "string" then f = { category = f } end
    local items, unexplored = P.findItems(p, f, a.where or "all", num(a.radius) or 10, num(a.limit) or 40)
    return "ok", #items .. " items", { items = items, unexplored_containers = unexplored }
end })

Tool("get_item", { kind = "query", params = { "id" }, fn = function(a, ctx, p)
    local it, where = P.findItemById(p, a.id or a.item_id, num(a.radius) or 15)
    if not it then return "error", "item not found nearby" end
    if instanceof(it, "IsoWorldInventoryObject") then it = it:getItem() end
    local inf = P.itemInfo(it, true)
    inf.where = where
    return "ok", tostring(inf.name), inf
end })

Tool("get_building", { kind = "query", params = { "id" }, fn = function(a, ctx, p)
    local b
    if a.id then
        P.eachSquare(p:getX(), p:getY(), p:getZ(), 30, function(sq)
            local bb = sq:getBuilding()
            if bb and P.buildingKey(bb) == tostring(a.id) then b = bb; return "break" end
        end)
    else
        b = p:getCurrentBuilding()
    end
    if not b then return "error", a.id and "building not found nearby" or "player is not in a building" end
    local info = P.buildingInfo(b, p)
    local _, def = P.buildingKey(b)
    local rooms = U.array({})
    local rl = def and U.try(def, "getRooms")
    local total, visited = 0, 0
    if rl then
        for i = 0, rl:size() - 1 do
            local rd = rl:get(i)
            local r = { name = U.try(rd, "getName"), z = U.try(rd, "getZ"), explored = U.try(rd, "isExplored") == true,
                        x = U.try(rd, "getX"), y = U.try(rd, "getY"), x2 = U.try(rd, "getX2"), y2 = U.try(rd, "getY2") }
            local room = U.try(rd, "getIsoRoom")
            local cl = room and U.try(room, "getContainer")
            if cl then
                r.containers = cl:size()
                total = total + cl:size()
            end
            rooms[#rooms + 1] = r
        end
    end
    info.rooms_list = rooms
    info.containers_total = total
    return "ok", "building " .. tostring(info.id), info
end })

Tool("get_places", { kind = "query", always = false, fn = function(a, ctx, p)
    local mem = PZBridge.mem()
    local out = U.array({})
    for name, pl in pairs(mem.places) do
        local c = U.shallowCopy(pl)
        c.name = name
        c.dist = U.round(U.dist(pl.x, pl.y, p:getX(), p:getY()), 1)
        out[#out + 1] = c
    end
    table.sort(out, function(x, y) return x.dist < y.dist end)
    return "ok", #out .. " places", { places = out }
end })

Tool("get_guard", { kind = "query", always = true, fn = function(a, ctx, p)
    return "ok", "guard", PZBridge.guard
end })

---------------------------------------------------------------------------
-- Управление
---------------------------------------------------------------------------

Tool("stop", { kind = "control", fn = function(a, ctx, p)
    PZBridge.stopAll("stop command")
    return "ok", "stopped"
end })

local function setPause(on)
    local sc = UIManager and UIManager.getSpeedControls and UIManager.getSpeedControls()
    if sc then
        pcall(sc.SetCurrentGameSpeed, sc, on and 0 or 1)
    else
        setGameSpeed(on and 0 or 1)
    end
end
PZBridge.setPause = setPause

Tool("pause", { kind = "control", fn = function(a, ctx, p)
    setPause(true)
    return "ok", "paused"
end })

-- Явно сняли паузу, зная про зомби рядом: автопауза не срабатывает сразу снова
-- (повторно только если зомби вплотную, ближе 2 клеток, и прошло 8 секунд).
local function disarmAutopause()
    S.autoPauseArmed = false
    S.lastAutoPauseMs = U.nowMs()
end

-- Скорость игры: 1 обычная, 2-4 ускорение (как кнопки в правом верхнем углу).
-- Для долгих безопасных дел: чтение, сон, ожидание. Автопауза при зомби рядом останавливает время.
Tool("set_speed", { kind = "control", params = { "speed" }, fn = function(a, ctx, p)
    local sp = math.floor(num(a.speed) or 1)
    if sp < 1 or sp > 4 then return "error", "speed must be 1..4 (use pause for 0)" end
    local sc = UIManager and UIManager.getSpeedControls and UIManager.getSpeedControls()
    if not sc then return "error", "speed controls not available" end
    pcall(sc.SetCurrentGameSpeed, sc, sp)
    S.alert = nil
    return "ok", "game speed " .. sp
end })

Tool("unpause", { kind = "control", fn = function(a, ctx, p)
    disarmAutopause()
    setPause(false)
    S.alert = nil
    return "ok", "game running"
end })

Tool("resume", { kind = "control", fn = function(a, ctx, p)
    local job = S.pausedJob
    if not job then return "error", "no paused job" end
    S.pausedJob = nil
    if isGamePaused() then setPause(false) end
    PZBridge.startJob(job, ctx)
    return "running", "resuming " .. tostring(job.name)
end })

Tool("set_guard", { kind = "control", always = false, fn = function(a, ctx, p)
    local changed = {}
    for k, v in pairs(a) do
        if PZBridge.guard[k] ~= nil then
            local cur = PZBridge.guard[k]
            if type(cur) == "boolean" then
                if v == "on" or v == "true" or v == true or v == 1 then v = true
                elseif v == "off" or v == "false" or v == false or v == 0 then v = false end
            elseif type(cur) == "number" then v = num(v) end
            if type(v) == type(cur) then
                PZBridge.guard[k] = v
                changed[k] = v
            end
        end
    end
    S.autoPauseArmed = true
    return "ok", "guard updated", { guard = PZBridge.guard, changed = changed }
end })

Tool("autopause", { kind = "control", params = { "value", "distance" }, fn = function(a, ctx, p)
    local v = tostring(a.value or "on")
    PZBridge.guard.autopause = (v == "on" or v == "true" or v == "1")
    if num(a.distance) then PZBridge.guard.pause_distance = num(a.distance) end
    return "ok", "autopause " .. (PZBridge.guard.autopause and "on" or "off")
end })

Tool("autoflee", { kind = "control", params = { "value" }, fn = function(a, ctx, p)
    local v = tostring(a.value or "on")
    PZBridge.guard.autoflee = (v == "on" or v == "true" or v == "1")
    return "ok", "autoflee " .. (PZBridge.guard.autoflee and "on" or "off")
end })

Tool("reply", { kind = "control", always = true, params = { "text" }, fn = function(a, ctx, p)
    local text = tostring(a.text or "")
    if text == "" then return "error", "empty text" end
    PZBridge.chatAdd("agent", text)
    if a.say ~= false then pcall(p.Say, p, text) end
    PZBridge.event("reply", { text = text }, text)
    return "ok", "sent"
end })

Tool("say", { kind = "control", params = { "text" }, fn = function(a, ctx, p)
    p:Say(tostring(a.text or ""))
    return "ok", "said"
end })

-- Крик (клавиша Q в игре): стоя - громко, зомби вокруг слышат и идут на звук;
-- крадучись - шёпот. whisper=true/false временно включает или выключает скрытность.
Tool("shout", { params = { "whisper" }, fn = function(a, ctx, p)
    local wasSneak = p:isSneaking()
    if a.whisper == true and not wasSneak then p:setSneaking(true) end
    if a.whisper == false and wasSneak then p:setSneaking(false) end
    local quiet = p:isSneaking()
    local ok = pcall(p.Callout, p, true)
    if a.whisper ~= nil then p:setSneaking(wasSneak) end
    if not ok then return "error", "callout failed" end
    PZBridge.event("shout", { loud = not quiet }, quiet and "whispered" or "shouted loud")
    if quiet then return "ok", "whispered (quiet, almost no noise)" end
    return "ok", "shouted loud: zombies nearby will hear it and come"
end })

Tool("mark_place", { kind = "control", params = { "name", "x", "y", "z" }, fn = function(a, ctx, p)
    if not a.name or a.name == "" then return "error", "place name required" end
    local x, y, z = num(a.x) or math.floor(p:getX()), num(a.y) or math.floor(p:getY()), num(a.z) or math.floor(p:getZ())
    local mem = PZBridge.mem()
    local b = P.square(x, y, z)
    local bkey = b and b:getBuilding() and P.buildingKey(b:getBuilding()) or nil
    mem.places[tostring(a.name)] = { x = x, y = y, z = z, note = a.note, building = bkey, t = PZBridge.gameTimeStr() }
    PZBridge.saveMemFile()
    return "ok", "place marked: " .. tostring(a.name), mem.places[tostring(a.name)]
end })

Tool("forget_place", { kind = "control", params = { "name" }, fn = function(a, ctx, p)
    local mem = PZBridge.mem()
    mem.places[tostring(a.name)] = nil
    PZBridge.saveMemFile()
    return "ok", "place forgotten"
end })

Tool("forget_visited", { kind = "control", fn = function(a, ctx, p)
    local mem = PZBridge.mem()
    mem.visitedBuildings = {}
    mem.visitedContainers = {}
    if a.known then mem.knownContainers = {} end
    return "ok", "visited memory cleared"
end })

---------------------------------------------------------------------------
-- Движение и циклы
---------------------------------------------------------------------------

Tool("move_to", { params = { "x", "y", "z", "mode" }, fn = function(a, ctx, p)
    local x, y, z = xyz(a, p)
    if a.place then
        local pl = PZBridge.mem().places[tostring(a.place)]
        if not pl then return "error", "no such place: " .. tostring(a.place) end
        x, y, z = pl.x, pl.y, pl.z
    end
    if not x or not y then return "error", "x and y required (or place)" end
    return L.startMoveTo(ctx, p, x, y, z, a)
end })

Tool("move_rel", { params = { "dx", "dy", "mode" }, fn = function(a, ctx, p)
    local dx, dy = num(a.dx) or 0, num(a.dy) or 0
    return L.startMoveTo(ctx, p, p:getX() + dx, p:getY() + dy, p:getZ(), a)
end })

Tool("flee", { params = { "distance", "mode" }, fn = function(a, ctx, p)
    return L.startFlee(ctx, p, { distance = num(a.distance), mode = a.mode, x = num(a.x), y = num(a.y) })
end })

Tool("search", { params = { "scope", "target" }, fn = function(a, ctx, p)
    return L.startSearch(ctx, p, a)
end })

Tool("fight", { params = { "until", "radius" }, fn = function(a, ctx, p)
    if a.kills and not a["until"] then a["until"] = "kills:" .. tostring(a.kills) end
    -- бой идёт к зомби намеренно: автопаузу не ждём, паузу снимаем
    disarmAutopause()
    if a.unpause ~= false then setPause(false); S.alert = nil end
    if a.radius then a.radius = num(a.radius) end
    return L.startFight(ctx, p, a)
end })

Tool("wait", { params = { "seconds" }, fn = function(a, ctx, p)
    return L.startWait(ctx, p, { seconds = num(a.seconds), game_minutes = num(a.game_minutes), interrupt_on_threat = a.interrupt_on_threat })
end })

Tool("face", { params = { "x", "y" }, fn = function(a, ctx, p)
    local x, y = num(a.x), num(a.y)
    if not x or not y then return "error", "x and y required" end
    p:faceLocation(x, y)
    return "ok", "turned"
end })

Tool("attack", { params = { "target" }, fn = function(a, ctx, p)
    local zs = P.zombies(p, 4, true)
    local target
    for _, z in ipairs(zs) do
        if a.target == nil or z.id == num(a.target) then target = z; break end
    end
    if not target then return "error", "no zombies nearby" end
    if target.dist > L.weaponRange(p) + 0.6 then return "error", "zombie too far (" .. target.dist .. ")" end
    if L.attack(p, target.obj) then return "ok", "attacked zombie " .. tostring(target.id) end
    return "error", "attack did not start"
end })

---------------------------------------------------------------------------
-- Предметы
---------------------------------------------------------------------------

Tool("take", { params = { "what", "from" }, fn = function(a, ctx, p)
    local spec = itemSpec(a) or { all = true }
    local count = num(a.count) or (spec.all and 999) or 1
    local from = a.from
    -- 1) конкретный контейнер
    local srcC, srcO
    local items = {}
    if from and from ~= "nearby" and from ~= "floor" then
        srcC, srcO = P.resolveContainer(from)
        if not srcC then return "error", "container " .. tostring(from) .. " not found" end
        if not U.try(srcC, "isExplored") then
            local d = U.dist(srcO:getX() + 0.5, srcO:getY() + 0.5, p:getX(), p:getY())
            if d < 2 then
                L.exploreContainer(srcC, p)
                L.rememberContainer(from, srcC)
            else
                return "error", "container not explored yet: run search scope=container target=" .. tostring(from) .. " first"
            end
        end
        for _, it in ipairs(P.containerItems(srcC)) do
            if spec.all or (spec.id and it:getID() == spec.id) or (spec.filter and P.matches(it, spec.filter)) then
                items[#items + 1] = it
            end
        end
    else
        -- 2) рядом: открытые контейнеры и пол
        if spec.id then
            local it = P.findItemById(p, spec.id, num(a.radius) or 10)
            if it then items[1] = it end
        else
            local list = P.findItems(p, spec.filter, "nearby", num(a.radius) or 6, 50)
            for _, inf in ipairs(list) do
                if from ~= "floor" or inf.where == "floor" then
                    local it = P.findItemById(p, inf.id, num(a.radius) or 6)
                    if it then items[#items + 1] = it end
                end
            end
        end
    end
    if #items == 0 then return "error", "no matching items" end
    -- берём только из одного источника за команду (иначе ванильная ходьба сбросит очередь)
    local first = items[1]
    local taken = U.array({})
    if instanceof(first, "IsoWorldInventoryObject") then
        local sq = first:getSquare()
        if not luautils.walkAdj(p, sq, true) then return "error", "cannot get close" end
        for i = 1, math.min(count, #items) do
            local wo = items[i]
            if instanceof(wo, "IsoWorldInventoryObject") and wo:getSquare() == sq then
                local it = wo:getItem()
                ISTimedActionQueue.add(ISInventoryTransferUtil.newInventoryTransferAction(p, it, it:getContainer(), p:getInventory()))
                taken[#taken + 1] = P.itemInfo(it, false)
            end
        end
    else
        local c = first:getContainer()
        if c == p:getInventory() then return "error", "item already in inventory" end
        if not luautils.walkToContainer(c, pnum(p)) then return "error", "cannot reach the container" end
        for i = 1, math.min(count, #items) do
            local it = items[i]
            if not instanceof(it, "IsoWorldInventoryObject") and it:getContainer() == c then
                ISTimedActionQueue.add(ISInventoryTransferUtil.newInventoryTransferAction(p, it, c, p:getInventory()))
                taken[#taken + 1] = P.itemInfo(it, false)
            end
        end
    end
    ctx.data = { taken = taken }
    return L.actionJob(ctx, "take", function(job, pl)
        return "done", "took " .. #taken, { taken = taken }
    end, "taking " .. #taken, T("UI_PZBridge_StepTake", #taken))
end })

Tool("loot", { params = { "x", "y", "z", "what" }, fn = function(a, ctx, p)
    local x, y, z = xyz(a, p)
    local sq = P.square(x, y, z)
    if not sq then return "error", "square not found" end
    local objs = sq:getObjects()
    for i = 0, objs:size() - 1 do
        local o = objs:get(i)
        if (U.try(o, "getContainerCount") or 0) > 0 then
            local na = U.shallowCopy(a)
            na.from = P.containerId(sq, i, 0)
            return PZBridge.tools.take.fn(na, ctx, p)
        end
    end
    return "error", "no container on the square"
end })

Tool("drop", { params = { "what" }, fn = function(a, ctx, p)
    local it, err = invItem(p, a)
    if not it then return "error", err end
    ISInventoryPaneContextMenu.dropItem(it, pnum(p))
    local nm = tostring(it:getDisplayName())
    return L.actionJob(ctx, "drop", nil, "dropping " .. nm, T("UI_PZBridge_StepDrop", nm))
end })

Tool("transfer", { params = { "what", "to" }, fn = function(a, ctx, p)
    local it, err = invItem(p, a)
    if not it then return "error", err end
    -- куда: "inventory" (основной инвентарь), id сумки в инвентаре или cid контейнера в мире
    local dest
    local inv = p:getInventory()
    local toId = num(a.to)
    if a.to == "inventory" or a.to == "main" then
        dest = inv
    elseif toId then
        local bag = inv:getItemWithID(toId)
        if not bag or not instanceof(bag, "InventoryContainer") then return "error", "bag " .. tostring(a.to) .. " not found in inventory" end
        dest = bag:getInventory()
    else
        dest = P.resolveContainer(a.to)
        if not dest then return "error", "destination container not found" end
        if not luautils.walkToContainer(dest, pnum(p)) then return "error", "cannot reach the container" end
    end
    if it:getContainer() == dest then return "ok", "already there" end
    if U.try(dest, "hasRoomFor", p, it) == false then return "error", "no room in destination" end
    ISTimedActionQueue.add(ISInventoryTransferUtil.newInventoryTransferAction(p, it, it:getContainer(), dest))
    local nm = tostring(it:getDisplayName())
    return L.actionJob(ctx, "transfer", nil, "transferring " .. nm, T("UI_PZBridge_StepTransfer", nm))
end })

Tool("equip", { params = { "what", "slot" }, fn = function(a, ctx, p)
    local it, err = invItem(p, a)
    if not it then return "error", err end
    local slot = a.slot or "primary"
    local nm0 = tostring(it:getDisplayName())
    -- слоты хотбара (спина, пояс): как ванильный ISHotbar при перетаскивании
    if slot == "back" or slot == "belt" or slot == "attach" then
        local hb = getPlayerHotbar and getPlayerHotbar(pnum(p))
        if not hb or not hb.availableSlot then return "error", "hotbar not available" end
        local atype = U.try(it, "getAttachmentType")
        if not atype then return "error", "item cannot be attached" end
        local want = (slot == "back" and "Back") or nil
        for idx, s in pairs(hb.availableSlot) do
            local okName = (want == nil) or s.name == want or s.slotType == want
            if slot == "belt" then okName = s.slotType ~= "Back" and s.name ~= "Back" end
            if okName and s.def and s.def.attachments and s.def.attachments[atype] then
                if hb.attachedItems and hb.attachedItems[idx] == it then return "ok", "already attached: " .. nm0 end
                hb:attachItem(it, s.def.attachments[atype], idx, s.def, true)
                return L.actionJob(ctx, "equip", function(job, pl)
                    local sl = U.try(it, "getAttachedSlot")
                    if sl ~= nil and sl ~= -1 then return "done", "attached (" .. tostring(s.name) .. "): " .. nm0 end
                    return "failed", "could not attach"
                end, "attaching " .. nm0, T("UI_PZBridge_StepEquip", nm0))
            end
        end
        return "error", "no hotbar slot for attachment type " .. tostring(atype)
    end
    local two = slot == "both" or (U.try(it, "isTwoHandWeapon") == true) or (U.try(it, "isRequiresEquippedBothHands") == true)
    ISInventoryPaneContextMenu.equipWeapon(it, slot ~= "secondary", two, pnum(p))
    local nm = tostring(it:getDisplayName())
    return L.actionJob(ctx, "equip", function(job, pl)
        if pl:getPrimaryHandItem() == it or pl:getSecondaryHandItem() == it then return "done", "in hands: " .. nm end
        return "failed", "could not equip"
    end, "equipping " .. nm, T("UI_PZBridge_StepEquip", nm))
end })

Tool("unequip", { params = { "what" }, fn = function(a, ctx, p)
    local it
    if a.slot == "secondary" then it = p:getSecondaryHandItem()
    elseif itemSpec(a) then it = invItem(p, a)
    else it = p:getPrimaryHandItem() or p:getSecondaryHandItem() end
    if not it then return "ok", "hands already empty" end
    ISInventoryPaneContextMenu.unequipItem(it, pnum(p))
    local nm = tostring(it:getDisplayName())
    return L.actionJob(ctx, "unequip", nil, "unequipping " .. nm, T("UI_PZBridge_StepUnequip", nm))
end })

Tool("wear", { params = { "what" }, fn = function(a, ctx, p)
    local it, err = invItem(p, a)
    if not it then return "error", err end
    ISInventoryPaneContextMenu.wearItem(it, pnum(p))
    local nm = tostring(it:getDisplayName())
    return L.actionJob(ctx, "wear", nil, "putting on " .. nm, T("UI_PZBridge_StepWear", nm))
end })

local function pickWoundPart(p, partName)
    local parts = p:getBodyDamage():getBodyParts()
    local best
    for i = 0, parts:size() - 1 do
        local bp = parts:get(i)
        local name = tostring(bp:getType())
        if partName and name == partName then return bp end
        if not partName and not bp:bandaged() then
            if (bp:getBleedingTime() or 0) > 0 then return bp end
            if not best and (bp:scratched() or bp:bitten() or bp:isCut() or bp:isDeepWounded()) then best = bp end
        end
    end
    return best
end

-- Ремесло B42 из инвентаря (как правый клик по предмету -> рецепт):
-- рецепты, доступные для предмета, и запуск рецепта.
local function itemRecipes(p, it)
    local containers = ISInventoryPaneContextMenu.getContainers(p)
    local ok, list = pcall(CraftRecipeManager.getUniqueRecipeItems, it, p, containers)
    if not ok or not list then return {}, containers end
    local out = {}
    for i = 0, list:size() - 1 do out[#out + 1] = list:get(i) end
    return out, containers
end

local function recipeName(r)
    return tostring(U.try(r, "getName") or "?")
end

-- Карта: все здания мира в радиусе (по метаданным карты, как у игрока на бумажной карте).
-- Тип по комнатам: жилое (спальни, кухни), магазин, склад и т.п.
local function compass(dx, dy)
    -- в PZ x растёт на восток, y на юг
    local a = math.atan2(-dy, dx) * 180 / math.pi
    if a < 0 then a = a + 360 end
    local names = { "E", "NE", "N", "NW", "W", "SW", "S", "SE" }
    return names[math.floor((a + 22.5) / 45) % 8 + 1]
end

local SHOP_ROOMS = { grocery = true, gigamart = true, conveniencestore = true, pharmacy = true, toolstore = true,
    hardwarestore = true, gasstore = true, liquorstore = true, clothesstore = true, sportstore = true,
    gunstore = true, bookstore = true, policestorage = true, hospitalroom = true, medclinic = true }

Tool("map", { kind = "control", params = { "radius", "type", "limit" }, fn = function(a, ctx, p)
    local radius = num(a.radius) or 150
    local limit = num(a.limit) or 25
    local want = a.type or "any"
    local mg = getWorld():getMetaGrid()
    local list = U.try(mg, "getBuildings")
    if not list then return "error", "map data not available" end
    local mem = PZBridge.mem()
    local px, py = p:getX(), p:getY()
    local out = {}
    for i = 0, list:size() - 1 do
        local def = list:get(i)
        local x1, y1, x2, y2 = def:getX(), def:getY(), def:getX2(), def:getY2()
        local cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
        local d = U.dist(cx, cy, px, py)
        if d <= radius then
            local rooms = U.try(def, "getRooms")
            local names, kinds = {}, { residential = false, shop = false }
            if rooms then
                for r = 0, rooms:size() - 1 do
                    local n = tostring(U.try(rooms:get(r), "getName") or "")
                    local rz = U.try(rooms:get(r), "getZ")
                    if rz then kinds.levels = kinds.levels or {}; kinds.levels[rz] = true end
                    names[n] = (names[n] or 0) + 1
                    if n == "bedroom" or n == "kitchen" or n == "livingroom" then kinds.residential = true end
                    if SHOP_ROOMS[n] then kinds.shop = true end
                end
            end
            local t = kinds.shop and "shop" or (kinds.residential and "house" or "other")
            if want == "any" or want == t then
                local key = U.try(def, "getIDString") or tostring(U.try(def, "getID"))
                local rl = {}
                for n, c in pairs(names) do rl[#rl + 1] = (c > 1) and (n .. "x" .. c) or n end
                table.sort(rl)
                out[#out + 1] = {
                    id = key, type = t, dist = U.round(d, 0), dir = compass(cx - px, cy - py),
                    x = math.floor(cx), y = math.floor(cy), size = (x2 - x1) .. "x" .. (y2 - y1),
                    rooms = table.concat(rl, ","), visited = mem.visitedBuildings[key] == true,
                    blocked = (not L.expireAlarm(key)) and mem.blockedBuildings and mem.blockedBuildings[key] ~= nil or false,
                    alarm = mem.alarmBuildings and mem.alarmBuildings[key] ~= nil or false,
                    explored = U.try(def, "isAllExplored") == true,
                }
                if kinds.levels then
                    local lv = {}
                    for z in pairs(kinds.levels) do lv[#lv + 1] = z end
                    table.sort(lv)
                    out[#out].levels = table.concat(lv, ",")
                    out[#out].underground = lv[1] < 0
                end
            end
        end
    end
    table.sort(out, function(x, y) return x.dist < y.dist end)
    local res = U.array({})
    for i = 1, math.min(limit, #out) do res[#res + 1] = out[i] end
    ctx.data = { buildings = res, total = #out, radius = radius }
    return "ok", #out .. " buildings within " .. radius, ctx.data
end })

-- Настройки песочницы, от которых зависит стратегия (что известно игроку из настроек мира).
Tool("get_sandbox", { kind = "control", params = {}, fn = function(a, ctx, p)
    local sv = SandboxVars or {}
    local zc = sv.ZombieConfig or {}
    local keys = { "Zombies", "Distribution", "DayLength", "StartMonth", "WaterShut", "WaterShutModifier",
        "ElecShut", "ElecShutModifier", "Alarm", "LockedHouses", "FoodLoot", "WeaponLoot", "MedicalLoot",
        "MultiHitZombies", "MuscleStrainFactor", "Helicopter", "NightDarkness" }
    local out = {}
    for _, k in ipairs(keys) do if sv[k] ~= nil then out[k] = sv[k] end end
    local zkeys = { "Speed", "Strength", "Toughness", "Transmission", "Mortality", "Reanimate", "Cognition",
        "Memory", "Sight", "Hearing", "FollowSoundDistance", "RallyGroupSize" }
    out.ZombieConfig = {}
    for _, k in ipairs(zkeys) do if zc[k] ~= nil then out.ZombieConfig[k] = zc[k] end end
    out.days_survived = U.round((getGameTime() and getGameTime():getWorldAgeHours() or 0) / 24, 2)
    ctx.data = out
    return "ok", "sandbox settings", out
end })

Tool("set_sandbox", { kind = "control", params = { "name", "value" }, fn = function(a, ctx, p)
    if not a.name or a.value == nil then return "error", "name and value required (e.g. name=MultiHitZombies value=true)" end
    local ok, res = PZBridge.applySandbox(a.name, a.value)
    if not ok then return "error", res end
    local m = PZBridge.mem()
    m.sandbox = m.sandbox or {}
    m.sandbox[tostring(a.name)] = a.value
    PZBridge.saveMemFile()
    ctx.data = { name = tostring(a.name), value = res }
    return "ok", tostring(a.name) .. " = " .. tostring(res) .. " (kept for this world, set again on every load)", ctx.data
end })

Tool("recipes", { kind = "control", params = { "what" }, fn = function(a, ctx, p)
    local it, err = invItem(p, a)
    if not it then return "error", err end
    local rs = itemRecipes(p, it)
    local names = U.array({})
    for _, r in ipairs(rs) do
        local tn = U.try(r, "getTranslationName")
        names[#names + 1] = { name = recipeName(r), title = tn and getText(tn) or nil }
    end
    ctx.data = { item = P.itemInfo(it, false), recipes = names }
    return "ok", #names .. " recipes", ctx.data
end })

local function startCraft(p, it, wanted)
    local rs = itemRecipes(p, it)
    local recipe
    for _, r in ipairs(rs) do
        local n = recipeName(r)
        if n == wanted or string.lower(n) == string.lower(tostring(wanted)) then recipe = r; break end
    end
    if not recipe then
        local names = {}
        for _, r in ipairs(rs) do names[#names + 1] = recipeName(r) end
        return nil, "recipe " .. tostring(wanted) .. " is not available for this item; available: " .. table.concat(names, ", ")
    end
    ISInventoryPaneContextMenu.OnNewCraft(it, recipe, pnum(p), false)
    return recipe
end

Tool("craft", { params = { "what", "recipe" }, fn = function(a, ctx, p)
    local it, err = invItem(p, a)
    if not it then return "error", err end
    if not a.recipe then return "error", "recipe required (see the recipes tool)" end
    local r, e = startCraft(p, it, a.recipe)
    if not r then return "error", e end
    local nm = tostring(it:getDisplayName())
    return L.actionJob(ctx, "craft", nil, "crafting " .. tostring(a.recipe), T("UI_PZBridge_StepCraft", nm))
end })

-- Первая помощь: каждую рану (кровотечение первым, потом по тяжести) обработать,
-- если есть чем (спирт, спиртовые салфетки, дезинфектор), и перевязать чистым бинтом
-- или чистыми тряпками. Нет бинтов: порвать простыню, шторы или ненадетую одежду на тряпки.
-- Грязные тряпки не используются.
local function isCleanBandage(x)
    return U.try(x, "isCanBandage") == true and not string.find(tostring(x:getFullType()), "Dirty", 1, true)
end

local function isDisinfectant(x)
    local fc = U.try(x, "getFluidContainer")
    if fc then
        local amt = U.try(fc, "getAmount") or 0
        local props = U.try(fc, "getProperties")
        local alc = props and U.try(props, "getAlcohol") or 0
        return amt > 0.15 and (alc / amt + 0.001) >= 0.4
    end
    return U.try(x, "IsDrainable") == true and U.try(x, "getAlcoholPower") == 4.0
end

local RIPPABLE = { "Base.Sheet", "Base.Curtains" }

local function findRippable(p)
    for _, it in ipairs(P.inventoryItems(p)) do
        local ft = tostring(it:getFullType())
        for _, r in ipairs(RIPPABLE) do if ft == r then return it, "RipSheets" end end
    end
    -- хлопок рвётся руками, джинсы и кожа режутся ножницами или острым ножом (RipDenimClothing)
    for _, want in ipairs({ "RipClothing", "RipDenimClothing" }) do
        for _, it in ipairs(P.inventoryItems(p)) do
            if instanceof(it, "Clothing") and not U.try(it, "isWorn") and not U.try(it, "isEquipped") then
                for _, r in ipairs((itemRecipes(p, it))) do
                    if recipeName(r) == want then return it, want end
                end
            end
        end
    end
    return nil
end

local function woundList(p)
    local out = {}
    local parts = p:getBodyDamage():getBodyParts()
    for i = 0, parts:size() - 1 do
        local bp = parts:get(i)
        local hurt = (bp:getBleedingTime() or 0) > 0 or bp:scratched() or bp:bitten() or bp:isCut() or bp:isDeepWounded()
        -- повязка испачкалась (кровь, грязь): её надо снять и наложить чистую, иначе рана загноится
        local dirty = bp:bandaged() and (U.try(bp, "isBandageDirty") == true or (U.try(bp, "getBandageLife") or 1) <= 0)
        if (not bp:bandaged() and hurt) or dirty then
            out[#out + 1] = bp
        end
    end
    table.sort(out, function(x, y)
        local bx, by = (x:getBleedingTime() or 0) > 0, (y:getBleedingTime() or 0) > 0
        if bx ~= by then return bx end
        return (x:getHealth() or 100) < (y:getHealth() or 100)
    end)
    return out
end

Tool("first_aid", { params = {}, fn = function(a, ctx, p)
    local wounds = woundList(p)
    if #wounds == 0 then return "ok", "no unbandaged wounds" end
    local inv = P.inventoryItems(p)
    local bandages, disinf = {}, nil
    for _, it in ipairs(inv) do
        if isCleanBandage(it) then bandages[#bandages + 1] = it end
        if not disinf and isDisinfectant(it) then disinf = it end
    end
    local plan = U.array({})
    local ripped = nil
    if #bandages < #wounds then
        local src, recipe = findRippable(p)
        if src then
            ripped = tostring(src:getDisplayName())
            startCraft(p, src, recipe)
            plan[#plan + 1] = "rip " .. ripped
        end
    end
    -- обработка и бинты ставятся в очередь после разрыва: бинты берутся, когда дойдёт очередь
    local state = { i = 0, wounds = wounds, done = U.array({}), disinfected = 0, noBandage = 0 }
    local function queueNext(pl)
        state.i = state.i + 1
        local bp = state.wounds[state.i]
        if not bp then return false end
        local name = tostring(bp:getType())
        local b0
        for _, it in ipairs(P.inventoryItems(pl)) do if isCleanBandage(it) then b0 = it; break end end
        if bp:bandaged() then
            -- грязную повязку снять, только если есть чем заменить
            if not b0 then state.noBandage = state.noBandage + 1; return true end
            ISTimedActionQueue.add(ISApplyBandage:new(pl, pl, nil, bp, false))
            state.replaced = (state.replaced or 0) + 1
        end
        local d
        for _, it in ipairs(P.inventoryItems(pl)) do if isDisinfectant(it) then d = it; break end end
        if d and (U.try(bp, "getAlcoholLevel") or 0) <= 0 then
            ISInventoryPaneContextMenu.transferIfNeeded(pl, d)
            ISTimedActionQueue.add(ISDisinfect:new(pl, pl, d, bp))
            state.disinfected = state.disinfected + 1
        end
        local b
        for _, it in ipairs(P.inventoryItems(pl)) do if isCleanBandage(it) then b = it; break end end
        if b then
            ISInventoryPaneContextMenu.transferIfNeeded(pl, b)
            ISTimedActionQueue.add(ISApplyBandage:new(pl, pl, b, bp, true))
            state.done[#state.done + 1] = name
        else
            state.noBandage = state.noBandage + 1
        end
        return true
    end
    if not ripped then queueNext(p) end
    local nm = "first aid"
    return L.actionJob(ctx, "first_aid", function(job, pl)
        -- очередь пуста: следующая рана
        if queueNext(pl) then return "continue" end
        local left = woundList(pl)
        local msg = "bandaged: " .. table.concat(state.done, ", ") .. "; disinfected " .. state.disinfected
        if ripped then msg = msg .. "; ripped " .. ripped .. " into rags" end
        if #left > 0 then msg = msg .. "; still unbandaged " .. #left .. " (no clean bandages)" end
        return (#left == 0) and "done" or "failed", msg, { bandaged = state.done, disinfected = state.disinfected, left = #left }
    end, "first aid", T("UI_PZBridge_StepFirstAid"))
end })

Tool("use", { params = { "what", "how" }, fn = function(a, ctx, p)
    local how = a.how or "eat"
    local percent = num(a.percent) or 1
    local it, err
    if how == "eat" then
        it, err = invItem(p, itemSpec(a) and a or { filter = { category = "food" } })
        if not it then return "error", err end
        if not instanceof(it, "Food") then return "error", "this is not food" end
        ISInventoryPaneContextMenu.eatItem(it, percent, pnum(p))
        local nm = tostring(it:getDisplayName())
        return L.actionJob(ctx, "use", nil, "eating " .. nm, T("UI_PZBridge_StepEat", nm))
    elseif how == "drink" then
        it, err = invItem(p, itemSpec(a) and a or { filter = { category = "drink" } })
        if not it then
            it, err = invItem(p, { filter = { category = "water_clean" } })
        end
        if not it then return "error", err end
        local fc = U.try(it, "getFluidContainer")
        if fc and not fc:isEmpty() then
            if fc:isTainted() and not a.allow_dirty then return "error", "water is tainted: use allow_dirty=true or boil it" end
            ISInventoryPaneContextMenu.onDrinkFluid(it, percent, p)
        elseif instanceof(it, "Food") then
            ISInventoryPaneContextMenu.eatItem(it, percent, pnum(p))
        else
            return "error", "cannot drink from this"
        end
        local nm = tostring(it:getDisplayName())
        return L.actionJob(ctx, "use", nil, "drinking " .. nm, T("UI_PZBridge_StepDrink", nm))
    elseif how == "read" then
        it, err = invItem(p, a)
        if not it then return "error", err end
        ISInventoryPaneContextMenu.readItem(it, pnum(p))
        local nm = tostring(it:getDisplayName())
        return L.actionJob(ctx, "use", nil, "reading " .. nm, T("UI_PZBridge_StepRead", nm))
    elseif how == "pill" then
        it, err = invItem(p, a)
        if not it then return "error", err end
        ISInventoryPaneContextMenu.takePill(it, pnum(p))
        local nm = tostring(it:getDisplayName())
        return L.actionJob(ctx, "use", nil, "taking pill " .. nm, T("UI_PZBridge_StepPill", nm))
    elseif how == "apply_bandage" or how == "bandage" then
        it, err = invItem(p, itemSpec(a) and a or { filter = { category = "medical" } }, function(x) return U.try(x, "isCanBandage") == true end)
        if not it then return "error", err or "no bandage" end
        local part = pickWoundPart(p, a.part)
        if not part then return "error", "no unbandaged wounds" end
        ISInventoryPaneContextMenu.transferIfNeeded(p, it)
        ISTimedActionQueue.add(ISApplyBandage:new(p, p, it, part, true))
        local pname = tostring(part:getType())
        return L.actionJob(ctx, "use", function(job, pl)
            if part:bandaged() then return "done", "bandaged " .. pname end
            return "failed", "bandage not applied"
        end, "bandaging " .. pname, T("UI_PZBridge_StepBandage", pname))
    end
    return "error", "unknown how=" .. tostring(how) .. " (eat, drink, read, pill, apply_bandage)"
end })

Tool("eat", { params = { "what" }, fn = function(a, ctx, p)
    a.how = "eat"
    return PZBridge.tools.use.fn(a, ctx, p)
end })

-- Найти источник воды: по координатам или ближайший чистый.
local function waterSource(p, a)
    local x, y, z = xyz(a, p)
    if x and y then
        local o, _, sq = P.findObjectAt(x, y, z, "water")
        return o, sq
    end
    local o, sq = nearestObject(p, num(a.radius) or 10, function(o, sq)
        local w = P.waterSourceInfo(o, sq)
        return w ~= nil and (w.clean or a.allow_dirty) and (w.amount or 0) > 0
    end)
    return o, sq
end

Tool("drink_from", { params = { "x", "y", "z" }, fn = function(a, ctx, p)
    local o, sq = waterSource(p, a)
    if not o then return "error", "no water source nearby" end
    if U.try(o, "isTaintedWater") and not a.allow_dirty then
        return "error", "water source is tainted (allow_dirty=true to drink anyway)"
    end
    if (U.try(o, "getFluidAmount") or 0) <= 0 then return "error", "water source is empty" end
    local thirst = CharacterStat and p:getStats():get(CharacterStat.THIRST) or 0
    if thirst < 0.05 then return "error", "character is not thirsty" end
    if not luautils.walkAdjObject(p, o, true, true) then return "error", "cannot reach the water source" end
    ISTimedActionQueue.add(ISTakeWaterAction:new(p, nil, o, U.try(o, "isTaintedWater") == true))
    local on = tostring(P.objectName(o))
    return L.actionJob(ctx, "drink_from", function(job, pl)
        -- проверяем по жажде: путь мог не найтись, и тогда персонаж не попил
        local now = CharacterStat and pl:getStats():get(CharacterStat.THIRST) or 0
        if now < thirst - 0.02 then return "done", "drank, thirst " .. U.round(thirst, 2) .. " -> " .. U.round(now, 2) end
        return "failed", "did not drink: could not reach the source (locked building?)"
    end, "drinking from " .. on, T("UI_PZBridge_StepDrinkFrom", on))
end })

-- Стирка у раковины, ванны или бочки (как игрок): грязные бинты и тряпки становятся
-- чистыми (запас перевязок), одежда и оружие в крови отмываются, можно умыться самому.
-- what: bandages (по умолчанию) | clothes | weapons | all | self; item_id - одна вещь.
-- Вещь должна лежать в основном инвентаре: из сумок переносится сама.
local DIRTY_BANDAGES = { ["Base.BandageDirty"] = 1, ["Base.RippedSheetsDirty"] = 1, ["Base.DenimStripsDirty"] = 1, ["Base.LeatherStripsDirty"] = 1 }

local function washKind(it)
    if DIRTY_BANDAGES[tostring(it:getFullType())] or U.try(it, "getItemAfterCleaning") then return "bandages" end
    if instanceof(it, "Clothing") or instanceof(it, "InventoryContainer") then
        local blood = U.try(it, "getBloodLevel") or 0
        local dirt = U.try(it, "getDirtiness") or 0
        if blood > 0 or dirt > 0 then return "clothes" end
        return nil
    end
    if instanceof(it, "HandWeapon") and (U.try(it, "getBloodLevel") or 0) > 0 then return "weapons" end
    return nil
end

Tool("wash", { params = { "what", "x", "y", "z" }, fn = function(a, ctx, p)
    local what = tostring(a.what or "bandages")
    local o = waterSource(p, { x = a.x, y = a.y, z = a.z, radius = num(a.radius) or 12, allow_dirty = true })
    if not o then return "error", "no water source nearby (sink, bath, barrel)" end
    if (U.try(o, "getFluidAmount") or 0) <= 0 then return "error", "water source is empty" end
    local soaps = p:getInventory():getSoapList(nil, true)
    if what == "self" then
        ISWorldObjectContextMenu.onWashYourself(p, o, soaps)
        return L.actionJob(ctx, "wash", nil, "washing myself", T("UI_PZBridge_StepWash"))
    end
    local list = {}
    if a.item_id then
        local it = invItem(p, a)
        if not it then return "error", "no item " .. tostring(a.item_id) end
        list[1] = it
    else
        for _, it in ipairs(P.inventoryItems(p)) do
            local k = washKind(it)
            -- надетую одежду стирать только по what=clothes/all: мокрая одежда холодит
            if k and (what == "all" or what == k) then list[#list + 1] = it end
        end
    end
    if #list == 0 then return "ok", "nothing to wash (" .. what .. ")" end
    for _, it in ipairs(list) do ISInventoryPaneContextMenu.transferIfNeeded(p, it) end
    ISWorldObjectContextMenu.onWashClothing(p, o, soaps, list, nil)
    local names = U.array({})
    for _, it in ipairs(list) do names[#names + 1] = tostring(it:getDisplayName()) end
    ctx.data = { items = names, soap = soaps and soaps:size() > 0 or false }
    return L.actionJob(ctx, "wash", function(job, pl)
        return "done", "washed " .. #names .. " items", ctx.data
    end, "washing " .. #names .. " items", T("UI_PZBridge_StepWash"))
end })

-- Прочитать найденные карты (Луисвилл, Марч-Ридж, карты с заметками): они открывают
-- районы на карте мира и тайники. Окно карты не показывается, действие то же, что у игрока.
Tool("read_map", { params = { "item_id" }, fn = function(a, ctx, p)
    if not ISReadMapItem then return "error", "map reading is not available" end
    local list = {}
    for _, it in ipairs(P.inventoryItems(p)) do
        if instanceof(it, "MapItem") and (not a.item_id or it:getID() == num(a.item_id)) then list[#list + 1] = it end
    end
    if #list == 0 then return "error", "no map in the inventory" end
    local names = U.array({})
    for _, it in ipairs(list) do
        ISInventoryPaneContextMenu.transferIfNeeded(p, it)
        local act = ISReadMapItem:new(p, it)
        act.showUI = function() end
        ISTimedActionQueue.add(act)
        names[#names + 1] = tostring(it:getDisplayName())
    end
    return L.actionJob(ctx, "read_map", function(job, pl)
        return "done", "read " .. #names .. " maps: areas are on the world map now", { maps = names }
    end, "reading maps", T("UI_PZBridge_StepRead", names[1]))
end })

Tool("drink", { params = { "what" }, fn = function(a, ctx, p)
    a.how = "drink"
    local st, msg, data = PZBridge.tools.use.fn(a, ctx, p)
    if st ~= "error" then return st, msg, data end
    -- нет напитка в инвентаре: ближайший чистый источник
    return PZBridge.tools.drink_from.fn({ radius = 10 }, ctx, p)
end })

Tool("fill", { params = { "what", "x", "y", "z" }, fn = function(a, ctx, p)
    local it, err = invItem(p, itemSpec(a) and a or { filter = { category = "water_container" } }, function(x)
        local fc = U.try(x, "getFluidContainer")
        return fc ~= nil and not fc:isFull()
    end)
    if not it then return "error", err end
    local o = waterSource(p, a)
    if not o then return "error", "no water source nearby" end
    local tainted = U.try(o, "isTaintedWater") == true
    if tainted and not a.allow_dirty then return "error", "water source is tainted (allow_dirty=true)" end
    ISInventoryPaneContextMenu.transferIfNeeded(p, it)
    if not luautils.walkAdjObject(p, o, true, true) then return "error", "cannot reach the water source" end
    ISTimedActionQueue.add(ISTakeWaterAction:new(p, it, o, tainted))
    return L.actionJob(ctx, "fill", nil, "filling with water", T("UI_PZBridge_StepFill"))
end })

---------------------------------------------------------------------------
-- Двери, окна, баррикады
---------------------------------------------------------------------------

local function doorOrWindow(a, p, kind)
    local x, y, z = xyz(a, p)
    if not x or not y then return nil, "x y z required" end
    local o, k, sq = P.findObjectAt(x, y, z, kind or a.kind)
    if not o then return nil, "no door or window on the square" end
    return o, k, sq
end

local function openClose(wantOpen)
    return function(a, ctx, p)
        local o, k, sq = doorOrWindow(a, p)
        if not o then return "error", k end
        if (U.try(o, "IsOpen") == true) == wantOpen then return "ok", wantOpen and "already open" or "already closed" end
        if wantOpen and U.try(o, "isBarricaded") then return "error", "barricaded" end
        -- дверь: одна попытка, не открылась - заперта. Окно можно дёргать, пока его не заклинит насовсем.
        if wantOpen and k == "door" and L.isKnownLocked(o) then
            return "error", "door is locked (did not open earlier): find a key, another way, or break it"
        end
        if wantOpen and k ~= "door" and (U.try(o, "isPermaLocked") == true or L.isKnownLocked(o)) then
            return "error", "window is jammed for good: only smash_window is left, it is loud - last resort"
        end
        if not luautils.walkAdjWindowOrDoor(p, sq, o) then return "error", "cannot get close" end
        if k == "door" then
            ISTimedActionQueue.add(ISOpenCloseDoor:new(p, o))
        else
            if wantOpen and (U.try(o, "isLocked") or U.try(o, "isPermaLocked")) then
                -- ванильное действие попробует открыть; заблокированное окно не откроется
            end
            ISTimedActionQueue.add(ISOpenCloseWindow:new(p, o))
        end
        return L.actionJob(ctx, wantOpen and "open" or "close", function(job, pl)
            if (U.try(o, "IsOpen") == true) == wantOpen then return "done", wantOpen and "opened" or "closed" end
            if wantOpen then
                if k == "door" then
                    -- дверь не открылась с первого раза: заперта, запоминаем
                    L.markLocked(o)
                    return "failed", "door did not open: locked"
                end
                -- окно: пробуем снова, пока не откроется или пока его не заклинит насовсем
                if U.try(o, "isPermaLocked") == true then
                    L.markLocked(o)
                    return "failed", "window jammed for good after " .. (job.tries or 1) .. " tries: can only be smashed (loud)"
                end
                job.tries = (job.tries or 1) + 1
                if job.tries <= (num(a.tries) or 10) then
                    ISTimedActionQueue.add(ISOpenCloseWindow:new(pl, o))
                    return "continue"
                end
                return "failed", "window did not open after " .. (job.tries - 1) .. " tries (not jammed yet): try again later or another way"
            end
            return "failed", "did not work"
        end, (wantOpen and "opening " or "closing ") .. tostring(k),
            T(wantOpen and "UI_PZBridge_StepOpen" or "UI_PZBridge_StepClose", kindName(k)))
    end
end

Tool("open", { params = { "x", "y", "z", "kind" }, fn = openClose(true) })
Tool("close", { params = { "x", "y", "z", "kind" }, fn = openClose(false) })

local function lockUnlock(lock)
    return function(a, ctx, p)
        local o, k, sq = doorOrWindow(a, p, "door")
        if not o then return "error", k end
        if not luautils.walkAdjWindowOrDoor(p, sq, o) then return "error", "cannot get close" end
        ISTimedActionQueue.add(ISLockDoor:new(p, o, lock))
        return L.actionJob(ctx, lock and "lock" or "unlock", function(job, pl)
            local locked = (U.try(o, "isLocked") == true) or (U.try(o, "isLockedByKey") == true)
            if locked == lock then return "done", lock and "locked" or "unlocked" end
            return "failed", "no key or did not work"
        end, lock and "locking" or "unlocking", T(lock and "UI_PZBridge_StepLock" or "UI_PZBridge_StepUnlock"))
    end
end

Tool("lock", { params = { "x", "y", "z" }, fn = lockUnlock(true) })
Tool("unlock", { params = { "x", "y", "z" }, fn = lockUnlock(false) })

Tool("climb_window", { params = { "x", "y", "z" }, fn = function(a, ctx, p)
    local o, k, sq = doorOrWindow(a, p, "window")
    if not o then return "error", k end
    if U.try(o, "isBarricaded") then return "error", "window is barricaded" end
    if not (U.try(o, "IsOpen") or U.try(o, "isSmashed")) then return "error", "window is closed: open or smash_window first" end
    if not luautils.walkAdjWindowOrDoor(p, sq, o) then return "error", "cannot get close" end
    -- осколки в раме режут при пролезании: сначала убрать их (как в ванильном меню)
    local cleaned = false
    if U.try(o, "isSmashed") and not U.try(o, "isGlassRemoved") then
        ISTimedActionQueue.add(ISRemoveBrokenGlass:new(p, o))
        cleaned = true
    end
    ISTimedActionQueue.add(ISClimbThroughWindow:new(p, o, 0))
    -- залез в здание с улицы, а рядом зомби: закрыть окно за собой (если оно целое)
    local fromOutside = p:getCurrentSquare() and p:getCurrentSquare():getBuilding() == nil
    local willClose = a.close_behind ~= false and fromOutside and not U.try(o, "isSmashed")
        and #P.zombies(p, num(a.close_radius) or 25, false) > 0
    if willClose then L.queueClose(p, o) end
    return L.actionJob(ctx, "climb_window", function(job, pl)
        local msg = cleaned and "removed glass from the frame and climbed through" or "climbed through"
        if willClose then msg = msg .. ", closed the window behind (zombies nearby)" end
        return "done", msg
    end, "climbing through window", T("UI_PZBridge_StepClimb"))
end })

-- Разбить окно: громко (игра поднимает шум на 70 клеток) и оставляет осколки на полу,
-- по которым босиком можно получить глубокую рану. Только в крайнем случае:
-- нужен явный noisy_ok=true, и рядом не должно быть зомби.
Tool("smash_window", { params = { "x", "y", "z" }, fn = function(a, ctx, p)
    local o, k, sq = doorOrWindow(a, p, "window")
    if not o then return "error", k end
    if U.try(o, "isSmashed") then return "ok", "already smashed" end
    if U.try(o, "IsOpen") then return "error", "window is open: no need to smash it, use climb_window" end
    if a.noisy_ok ~= true then
        return "error", "smashing is loud (heard about 70 tiles away) and leaves broken glass: last resort only; call again with noisy_ok=true"
    end
    local safeR = num(a.safe_radius) or 20
    local zs = P.zombies(p, safeR, false)
    if #zs > 0 then
        return "error", #zs .. " zombies within " .. safeR .. " tiles: smashing now is dangerous, deal with them or move away first"
    end
    if not luautils.walkAdjWindowOrDoor(p, sq, o) then return "error", "cannot get close" end
    ISTimedActionQueue.add(ISSmashWindow:new(p, o))
    return L.actionJob(ctx, "smash_window", nil, "smashing window", T("UI_PZBridge_StepSmash"))
end })

-- Убрать битое стекло с пола (клетка x,y,z или ближайшая в радиусе 3).
Tool("pickup_glass", { params = { "x", "y", "z" }, fn = function(a, ctx, p)
    local glass
    if num(a.x) and num(a.y) then
        local _, g = P.hasGlass(P.square(num(a.x), num(a.y), num(a.z) or math.floor(p:getZ())))
        glass = g
    else
        local bestD
        P.eachSquare(p:getX(), p:getY(), p:getZ(), 3, function(sq)
            local has, g = P.hasGlass(sq)
            if has then
                local d = U.dist(sq:getX() + 0.5, sq:getY() + 0.5, p:getX(), p:getY())
                if not bestD or d < bestD then glass, bestD = g, d end
            end
        end)
    end
    if not glass then return "error", "no broken glass found" end
    if not luautils.walkAdj(p, glass:getSquare()) then return "error", "cannot get close" end
    ISTimedActionQueue.add(ISPickupBrokenGlass:new(p, glass))
    return L.actionJob(ctx, "pickup_glass", nil, "picking up broken glass", T("UI_PZBridge_StepGlass"))
end })

Tool("barricade", { params = { "x", "y", "z" }, fn = function(a, ctx, p)
    local o, k, sq = doorOrWindow(a, p, "barricadable")
    if not o then return "error", k end
    local inv = p:getInventory()
    local hammer = inv:getFirstTagEvalRecurse(ItemTag.HAMMER, notBroken)
    local plank = inv:getFirstTypeRecurse("Base.Plank")
    local nails = inv:getItemCount("Base.Nails", true)
    local missing = {}
    if not hammer then missing[#missing + 1] = "hammer" end
    if not plank then missing[#missing + 1] = "plank" end
    if nails < 2 then missing[#missing + 1] = "nails (need 2)" end
    if #missing > 0 then return "error", "missing: " .. table.concat(missing, ", ") end
    if P.isDoor(o) and U.try(o, "IsOpen") then return "error", "close the door first" end
    local before = barricadeCount(o)
    if not luautils.walkAdjWindowOrDoor(p, sq, o) then return "error", "cannot get close" end
    ISInventoryPaneContextMenu.transferIfNeeded(p, hammer)
    ISInventoryPaneContextMenu.transferIfNeeded(p, plank)
    if p:getPrimaryHandItem() ~= hammer then
        ISTimedActionQueue.add(ISEquipWeaponAction:new(p, hammer, 50, true, false))
    end
    if p:getSecondaryHandItem() ~= plank then
        ISTimedActionQueue.add(ISEquipWeaponAction:new(p, plank, 50, false, false))
    end
    ISTimedActionQueue.add(PZBBarricadeAction:new(p, o))
    return L.actionJob(ctx, "barricade", function(job, pl)
        local after = barricadeCount(o)
        if after > before or (before == 0 and U.try(o, "isBarricaded")) then
            return "done", "plank nailed (" .. after .. ")"
        end
        return "failed", "plank not nailed"
    end, "barricading", T("UI_PZBridge_StepBarricade"))
end })

Tool("unbarricade", { params = { "x", "y", "z" }, fn = function(a, ctx, p)
    local o, k, sq = doorOrWindow(a, p, "barricadable")
    if not o then return "error", k end
    if not U.try(o, "isBarricaded") then return "ok", "not barricaded" end
    local tool = p:getInventory():getFirstEvalRecurse(function(it)
        return it:hasTag(ItemTag.REMOVE_BARRICADE) and not it:isBroken()
    end)
    if not tool then return "error", "no tool (crowbar or claw hammer)" end
    if not luautils.walkAdjWindowOrDoor(p, sq, o) then return "error", "cannot get close" end
    ISInventoryPaneContextMenu.transferIfNeeded(p, tool)
    if p:getPrimaryHandItem() ~= tool then
        ISTimedActionQueue.add(ISEquipWeaponAction:new(p, tool, 50, true, false))
    end
    ISTimedActionQueue.add(ISUnbarricadeAction:new(p, o))
    return L.actionJob(ctx, "unbarricade", nil, "removing planks", T("UI_PZBridge_StepUnbarricade"))
end })

---------------------------------------------------------------------------
-- Сон и отдых
---------------------------------------------------------------------------

local function findBed(p, a)
    local x, y, z = xyz(a, p)
    if x and y then
        local o = P.findObjectAt(x, y, z, "bed")
        return o
    end
    local o = nearestObject(p, num(a.radius) or 12, function(o) return P.isBed(o) end)
    return o
end

-- Выключатели света в комнате или здании игрока (на его этаже) или на клетке x,y.
local function lightSwitches(p, scope, radius, x, y, z)
    local list = {}
    if x and y then
        local sq = P.square(x, y, z or p:getZ())
        if not sq then return list end
        local objs = sq:getObjects()
        for i = 0, objs:size() - 1 do
            if instanceof(objs:get(i), "IsoLightSwitch") then list[#list + 1] = objs:get(i) end
        end
        return list
    end
    local sq0 = p:getCurrentSquare()
    local myRoom = sq0 and sq0:getRoom()
    local myB = sq0 and sq0:getBuilding()
    if scope == "room" and not myRoom then return list, "player is not in a room" end
    if scope ~= "room" and not myB then return list, "player is not in a building" end
    P.eachSquare(p:getX(), p:getY(), p:getZ(), radius or 14, function(sq)
        if scope == "room" then
            if sq:getRoom() ~= myRoom then return end
        elseif sq:getBuilding() ~= myB then return end
        local objs = sq:getObjects()
        for i = 0, objs:size() - 1 do
            if instanceof(objs:get(i), "IsoLightSwitch") then list[#list + 1] = objs:get(i) end
        end
    end)
    return list
end

-- Включить/выключить свет ванильным пунктом меню (подходит к выключателю,
-- ISToggleLightAction). Возвращает сколько поставлено, сколько уже как надо, сколько без тока.
local function toggleLights(p, want, list)
    local r = { queued = 0, already = 0, no_power = 0, total = #list }
    for _, o in ipairs(list) do
        local on = U.try(o, "isActivated") == true
        if on == want then
            r.already = r.already + 1
        elseif U.try(o, "canSwitchLight") ~= true then
            r.no_power = r.no_power + 1
        else
            ISWorldObjectContextMenu.onToggleLight(nil, o, pnum(p))
            r.queued = r.queued + 1
        end
    end
    return r
end

-- Подготовка ко сну в текущем здании: выключить свет, задёрнуть шторы,
-- положить подушку на кровать (игра даёт сон лучше, если подушка лежит на кровати
-- или в руке). Возвращает сводку того, что поставлено в очередь.
local function prepareSleep(p, bed)
    local sq0 = p:getCurrentSquare()
    local myB = sq0 and sq0:getBuilding()
    local out = { lights = 0, curtains = 0, pillow = false }
    if myB then
        out.lights = toggleLights(p, false, (lightSwitches(p, "building", 14))).queued
        P.eachSquare(p:getX(), p:getY(), p:getZ(), 14, function(sq)
            if sq:getBuilding() ~= myB then return end
            local objs = sq:getObjects()
            for i = 0, objs:size() - 1 do
                local o = objs:get(i)
                local c
                if P.isWindow(o) then c = U.try(o, "HasCurtains") elseif instanceof(o, "IsoCurtain") then c = o end
                if c and U.try(c, "IsOpen") == true then
                    ISWorldObjectContextMenu.onOpenCloseCurtain(nil, c, pnum(p))
                    out.curtains = out.curtains + 1
                end
            end
        end)
    end
    if bed and bed:getSquare() then
        local pillow
        for _, it in ipairs(P.inventoryItems(p)) do
            if U.try(it, "hasTag", ItemTag.PILLOW) == true then pillow = it; break end
        end
        if pillow and luautils.walkAdj(p, bed:getSquare(), true) then
            ISInventoryPaneContextMenu.transferIfNeeded(p, pillow)
            ISTimedActionQueue.add(ISDropWorldItemAction:new(p, pillow, bed:getSquare(), 0.5, 0.5, 0.4, 0, false))
            out.pillow = true
        end
    end
    return out
end

Tool("prepare_sleep", { params = { "x", "y", "z" }, fn = function(a, ctx, p)
    local bed = findBed(p, a)
    local r = prepareSleep(p, bed)
    ctx.data = r
    return L.actionJob(ctx, "prepare_sleep", function(job, pl)
        return "done", "lights off " .. r.lights .. ", curtains closed " .. r.curtains .. (r.pillow and ", pillow on the bed" or ", no pillow"), r
    end, "preparing to sleep", T("UI_PZBridge_StepSleep"))
end })

Tool("sleep", { params = { "x", "y", "z" }, fn = function(a, ctx, p)
    local bed = findBed(p, a)
    if a.floor then bed = nil end
    local prep = { lights = 0, curtains = 0, pillow = false }
    if a.prepare ~= false then prep = prepareSleep(p, bed) end
    local phase = "prepare"
    local function startSleep(pl)
        ISWorldObjectContextMenu.onConfirmSleep(nil, { internal = "YES" }, pnum(pl), bed)
    end
    if not P.isBusy(p) then phase = "sleep"; startSleep(p) end
    return L.actionJob(ctx, "sleep", function(job, pl)
        if phase == "prepare" then
            phase = "sleep"
            startSleep(pl)
            return "continue"
        end
        local note = " (lights off " .. prep.lights .. ", curtains closed " .. prep.curtains .. (prep.pillow and ", pillow on the bed)" or ")")
        if pl:isAsleep() then return "done", "sleeping" .. (bed and " in bed" or " on the floor") .. note, prep end
        return "failed", "could not fall asleep (zombies nearby, pain, panic or not tired)" .. note, prep
    end, "going to sleep", T("UI_PZBridge_StepSleep"))
end })

Tool("rest", { params = { "x", "y", "z" }, fn = function(a, ctx, p)
    local bed = findBed(p, a)
    if bed then
        ISWorldObjectContextMenu.onRest(bed, pnum(p))
    else
        ISTimedActionQueue.add(ISSitOnGround:new(p, nil))
    end
    return L.actionJob(ctx, "rest", function(job, pl) return "done", "resting" end, "resting", T("UI_PZBridge_StepRest"))
end })

---------------------------------------------------------------------------
-- Изучение предметов (B42): ISResearchRecipe, как пункт меню «Изучить».
-- Меню показывает пункт, если getScriptItem():getResearchableRecipes(игрок, true)
-- не пуст; само действие берёт предмет в руки, учит все рецепты разом и
-- возвращает предмет туда, где он лежал (ISCraftingUI.ReturnItemToOriginalContainer).
---------------------------------------------------------------------------

local function researchList(p, it)
    local sc = U.try(it, "getScriptItem")
    if not sc then return nil end
    if U.try(sc, "hasResearchableRecipes") == false then return nil end
    local ok, list = pcall(sc.getResearchableRecipes, sc, p, true)
    if not ok or not list or list:size() == 0 then return nil end
    return list
end

local function recipeNames(list)
    local out = U.array({})
    for i = 0, list:size() - 1 do
        local r = list:get(i)
        local cr = ScriptManager.instance and ScriptManager.instance:getCraftRecipe(r)
        out[#out + 1] = tostring(cr and U.try(cr, "getName") or r)
    end
    return out
end

-- Поставить изучение предмета (в инвентаре или в контейнере рядом).
local function queueResearch(p, it)
    local c = it:getContainer()
    if c and not U.try(c, "isInCharacterInventory", p) then
        if not luautils.walkToContainer(c, pnum(p)) then return false, "cannot reach the container" end
    end
    ISInventoryPaneContextMenu.onResearchRecipe(it, p)
    return true
end

local function findResearchItem(p, a)
    local spec = itemSpec(a)
    if not spec then return nil, "item_id, filter or fullType required" end
    if spec.id then
        local it = P.findItemById(p, spec.id, num(a.radius) or 10)
        if not it then return nil, "item " .. tostring(spec.id) .. " not found in the inventory or explored containers nearby" end
        if instanceof(it, "IsoWorldInventoryObject") then return nil, "item is on the floor: take it first" end
        return it
    end
    return invItem(p, a, function(x) return researchList(p, x) ~= nil end)
end

Tool("research", { params = { "item_id" }, fn = function(a, ctx, p)
    local it, err = findResearchItem(p, a)
    if not it then return "error", err end
    local list = researchList(p, it)
    if not list then return "error", "nothing new to learn from " .. tostring(it:getDisplayName()) end
    if U.try(p, "tooDarkToRead") == true then return "error", "too dark to research: turn on a light or wait for daylight" end
    local names = recipeNames(list)
    local nm = tostring(it:getDisplayName())
    local ok, e = queueResearch(p, it)
    if not ok then return "error", e end
    return L.actionJob(ctx, "research", function(job, pl)
        local left = researchList(pl, it)
        if not left then return "done", "learned " .. #names .. " recipes from " .. nm .. ": " .. table.concat(names, ", "), { item = nm, learned = names } end
        return "failed", "research did not finish (too dark, interrupted or the item was moved)"
    end, "researching " .. nm, T("UI_PZBridge_StepResearch", nm))
end })

-- Все предметы, которые ещё дают рецепты: инвентарь и осмотренные контейнеры рядом.
local function researchCandidates(p, radius)
    local out, seenType = {}, {}
    local function add(it, where)
        local ft = tostring(it:getFullType())
        if seenType[ft] then return end
        if researchList(p, it) then
            seenType[ft] = true
            out[#out + 1] = { item = it, where = where, ft = ft }
        end
    end
    for _, it in ipairs(P.inventoryItems(p)) do add(it, "inventory") end
    local sq0 = p:getCurrentSquare()
    local myB = sq0 and sq0:getBuilding()
    P.eachSquare(p:getX(), p:getY(), p:getZ(), radius, function(sq)
        -- в здании только его контейнеры (через стену к соседям не ходим)
        if myB and sq:getBuilding() ~= myB then return end
        local objs = sq:getObjects()
        for i = 0, objs:size() - 1 do
            local o = objs:get(i)
            local cc = U.try(o, "getContainerCount") or 0
            for ci = 0, cc - 1 do
                local c = o:getContainerByIndex(ci)
                if c and U.try(c, "isExplored") then
                    for _, it in ipairs(P.containerItems(c)) do add(it, P.containerId(sq, i, ci)) end
                end
            end
        end
    end)
    return out
end

Tool("research_all", { params = { "radius" }, fn = function(a, ctx, p)
    local radius = U.clamp(num(a.radius) or 10, 1, 20)
    if U.try(p, "tooDarkToRead") == true then return "error", "too dark to research: turn on a light or wait for daylight" end
    local todo = researchCandidates(p, radius)
    if #todo == 0 then return "ok", "nothing new to research here (search containers first: unexplored ones are not counted)", { learned = U.array({}) } end
    local state = { i = 0, learned = U.array({}), failed = U.array({}), cur = nil }
    local function queueNext(pl)
        -- итог прошлого предмета
        if state.cur then
            if researchList(pl, state.cur.item) then
                state.failed[#state.failed + 1] = state.cur.name
            else
                state.learned[#state.learned + 1] = { item = state.cur.name, recipes = state.cur.names }
            end
            state.cur = nil
        end
        while state.i < #todo do
            state.i = state.i + 1
            local e = todo[state.i]
            local list = researchList(pl, e.item)
            if list then
                local ok = queueResearch(pl, e.item)
                if ok then
                    state.cur = { item = e.item, name = tostring(e.item:getDisplayName()), names = recipeNames(list) }
                    return true
                end
                state.failed[#state.failed + 1] = tostring(e.item:getDisplayName())
            end
        end
        return false
    end
    if not queueNext(p) then return "ok", "nothing new to research", { learned = state.learned } end
    return L.actionJob(ctx, "research_all", function(job, pl)
        if queueNext(pl) then
            job.step = "researching " .. state.cur.name .. " (" .. state.i .. "/" .. #todo .. ")"
            return "continue"
        end
        local res = { learned = state.learned, failed = state.failed, items = #todo }
        if #state.learned == 0 then return "failed", "could not research anything (dark or interrupted)", res end
        return "done", "researched " .. #state.learned .. " items" .. (#state.failed > 0 and (", failed " .. #state.failed) or ""), res
    end, "researching items", T("UI_PZBridge_StepResearchAll", #todo))
end })

---------------------------------------------------------------------------
-- Забор: ISClimbOverFence (наследник PZBClimbOverFence в PZB_Loops),
-- подход как в ISWorldObjectContextMenu.onClimbOverFence (luautils.walkAdjFence).
---------------------------------------------------------------------------

local DIR_STEP = { N = { 0, -1 }, S = { 0, 1 }, E = { 1, 0 }, W = { -1, 0 } }

Tool("climb_fence", { params = { "x", "y", "z", "direction" }, fn = function(a, ctx, p)
    local fence, dirName
    local allowTall = a.tall == true
    if a.direction then
        dirName = string.upper(tostring(a.direction))
        local st = DIR_STEP[dirName]
        if not st then return "error", "direction must be N, S, E or W" end
        local psq = p:getCurrentSquare()
        local n = psq and P.square(psq:getX() + st[1], psq:getY() + st[2], psq:getZ())
        fence = n and (U.try(psq, "getHoppableTo", n) or (allowTall and U.try(psq, "getWallHoppableTo", n)))
        if not fence then return "error", "no fence to climb on the " .. dirName .. " side of the player" end
    else
        local x, y, z = xyz(a, p)
        if x and y then
            local sq = P.square(x, y, z)
            if not sq then return "error", "square not found" end
            local objs = sq:getObjects()
            for i = 0, objs:size() - 1 do
                local o = objs:get(i)
                if U.try(o, "isHoppable") == true or (allowTall and U.try(o, "isTallHoppable") == true) then fence = o; break end
            end
        else
            fence = nearestObject(p, num(a.radius) or 3, function(o)
                return U.try(o, "isHoppable") == true or (allowTall and U.try(o, "isTallHoppable") == true)
            end)
        end
        if not fence then return "error", "no low fence there (tall=true for tall fences and walls, they can fail)" end
    end
    if U.try(fence, "isTallHoppable") == true and not allowTall then
        return "error", "this is a tall fence: climbing it needs strength and can fail; call with tall=true"
    end
    local dir = dirName and IsoDirections[dirName] or nil
    if not dirName then
        if not luautils.walkAdjFence(p, fence:getSquare(), fence) then return "error", "cannot get next to the fence" end
    else
        ISTimedActionQueue.clear(p)
    end
    S.fenceClimb = nil
    ISTimedActionQueue.add(PZBClimbOverFence:new(p, fence, dir))
    return L.actionJob(ctx, "climb_fence", function(job, pl)
        local fc = S.fenceClimb
        local sq = pl:getCurrentSquare()
        if fc and sq and (sq:getX() ~= fc.x or sq:getY() ~= fc.y) then
            return "done", "climbed over the fence", { x = sq:getX(), y = sq:getY(), z = sq:getZ() }
        end
        return "failed", "did not get over the fence (blocked, too tall or interrupted)"
    end, "climbing over a fence", T("UI_PZBridge_StepFence"))
end })

---------------------------------------------------------------------------
-- Карта мира (клавиша M): символы игрока. В B42 карта мира есть всегда, если
-- в песочнице SandboxVars.Map.AllowWorldMap (бумажная карта не нужна), а рисовать
-- на ней можно только с ручкой или карандашом в инвентаре (ISWorldMapSymbols:canWrite).
-- Символы хранятся в MapItem.getSingleton(), как у ISWorldMap, добавляем их через
-- тот же API (getSymbolsAPIv2():addTexture / addTranslatedText).
---------------------------------------------------------------------------

local PENS = {
    { item = "Pen", tag = "PEN", r = 0.129, g = 0.129, b = 0.129 },
    { item = "Pencil", tag = "PENCIL", r = 0.2, g = 0.2, b = 0.2 },
    { item = "RedPen", tag = "RED_PEN", r = 0.65, g = 0.054, b = 0.054 },
    { item = "BluePen", tag = "BLUE_PEN", r = 0.156, g = 0.188, b = 0.49 },
    { item = "GreenPen", tag = "GREEN_PEN", r = 0.06, g = 0.39, b = 0.17 },
}

local function findPen(p, want)
    local inv = p:getInventory()
    for _, pen in ipairs(PENS) do
        if not want or string.lower(want) == string.lower(pen.item) then
            local tag = ItemTag and ItemTag[pen.tag]
            if (tag and U.try(inv, "containsTagRecurse", tag) == true) or U.try(inv, "containsTypeRecurse", pen.item) == true then
                return pen
            end
        end
    end
    return nil
end

local mapUI, mapUISession = nil, nil
local function symbolsAPI()
    if ISWorldMap_instance and ISWorldMap_instance.mapAPI then
        return ISWorldMap_instance.mapAPI:getSymbolsAPIv2()
    end
    if not mapUI or mapUISession ~= S.session then
        local ui = {}
        ui.javaObject = UIWorldMap.new(ui)
        ui.mapAPI = ui.javaObject:getAPIv3()
        ui.mapAPI:setMapItem(MapItem.getSingleton())
        mapUI, mapUISession = ui, S.session
    end
    return mapUI.mapAPI:getSymbolsAPIv2()
end

-- Поставить символ (и/или подпись) на карту мира. Возвращает "ok"/"error", сообщение, данные.
local function mapMark(p, x, y, opts)
    opts = opts or {}
    if ISWorldMap and ISWorldMap.IsAllowed and not ISWorldMap.IsAllowed() then
        return "error", "the world map is disabled in this world (sandbox Map.AllowWorldMap)"
    end
    local pen = findPen(p, opts.pen)
    if not pen then
        return "error", "no pen or pencil in the inventory: the game needs one to draw on the map" .. (opts.pen and (" (" .. tostring(opts.pen) .. ")") or "")
    end
    local api = symbolsAPI()
    if not api then return "error", "world map symbols are not available" end
    local symbol = opts.symbol or "X"
    local scale = (ISMap and ISMap.SCALE) or 0.666
    local out = { x = math.floor(x), y = math.floor(y), pen = pen.item }
    if symbol ~= "text" then
        local def = MapSymbolDefinitions and MapSymbolDefinitions.getInstance():getSymbolById(symbol)
        if not def then return "error", "unknown map symbol " .. tostring(symbol) .. " (X, Checkmark, House, Skull, Exclamation, Question, Circle, Star, Lock, Apple, MedCross, Gun, Fuel, Waves... or symbol=text)" end
        local s = api:addTexture(symbol, x, y)
        if not s then return "error", "could not add the symbol" end
        s:setRGBA(pen.r, pen.g, pen.b, 1.0)
        s:setAnchor(0.5, 0.5)
        s:setScale(scale)
        out.symbol = symbol
    end
    local text = opts.text and tostring(opts.text) or nil
    if text and text ~= "" then
        local layer = api:getDefaultTextLayerID()
        local ty = y
        if symbol ~= "text" then ty = y + 6 end
        local t = api:addTranslatedText(text, layer, x, ty)
        if t then
            t:setRGBA(pen.r, pen.g, pen.b, 1.0)
            t:setAnchor(0.5, 0.5)
            t:setScale(scale)
            out.text = text
        end
    end
    pcall(function() p:playSoundLocal(symbol == "text" and "MapAddNote" or "MapAddSymbol") end)
    return "ok", "marked on the world map at " .. out.x .. "," .. out.y, out
end
PZBridge.mapMark = mapMark

local function buildingDefById(p, id)
    id = tostring(id)
    local b = p:getCurrentBuilding()
    if b then
        local key, def = P.buildingKey(b)
        if key == id then return def end
    end
    local list = U.try(getWorld():getMetaGrid(), "getBuildings")
    if not list then return nil end
    for i = 0, list:size() - 1 do
        local def = list:get(i)
        local key = U.try(def, "getIDString") or tostring(U.try(def, "getID"))
        if key == id then return def end
    end
    return nil
end

-- Крест в центр здания (один раз на здание; force=true поставит снова).
function PZBridge.mapMarkBuilding(p, id, opts)
    opts = opts or {}
    local def = buildingDefById(p, id)
    if not def then return "error", "building " .. tostring(id) .. " not found in map data" end
    local mem = PZBridge.mem()
    mem.mapMarks = mem.mapMarks or {}
    if mem.mapMarks[tostring(id)] and not opts.force then
        return "ok", "building already marked", mem.mapMarks[tostring(id)]
    end
    local cx, cy = (def:getX() + def:getX2()) / 2, (def:getY() + def:getY2()) / 2
    local st, msg, data = mapMark(p, cx, cy, { symbol = opts.symbol or "X", text = opts.text, pen = opts.pen })
    if st ~= "ok" then return st, msg, data end
    data.building = tostring(id)
    data.t = PZBridge.gameTimeStr()
    mem.mapMarks[tostring(id)] = data
    if opts.auto then PZBridge.event("map_mark", data, "searched building " .. tostring(id) .. " crossed out on the world map") end
    return "ok", "building " .. tostring(id) .. " marked on the world map", data
end

Tool("map_mark", { kind = "control", params = { "x", "y", "symbol", "text" }, fn = function(a, ctx, p)
    local x, y = num(a.x), num(a.y)
    if not x or not y then x, y = p:getX(), p:getY() end
    if a.symbol == "text" and not a.text then return "error", "text required for symbol=text" end
    return mapMark(p, x, y, { symbol = a.symbol or "X", text = a.text, pen = a.pen })
end })

Tool("map_mark_building", { kind = "control", params = { "id" }, fn = function(a, ctx, p)
    local id = a.id or a.building
    if not id then
        local b = p:getCurrentBuilding()
        if not b then return "error", "id required (or stand inside the building)" end
        id = P.buildingKey(b)
    end
    return PZBridge.mapMarkBuilding(p, id, { symbol = a.symbol, text = a.text, pen = a.pen, force = a.force == true })
end })

---------------------------------------------------------------------------
-- Простыня или штора с окна: ISRemoveSheetAction через
-- ISWorldObjectContextMenu.onRemoveCurtain (подход к клетке со шторой).
---------------------------------------------------------------------------

local function curtainOf(o)
    if instanceof(o, "IsoCurtain") then return o end
    if P.isWindow(o) or P.isDoor(o) then
        local c = U.try(o, "HasCurtains")
        if c then
            -- у двери простыня висит на самой двери: меню передаёт дверь
            if P.isDoor(o) then return o end
            return c
        end
    end
    return nil
end

local function curtainGone(c)
    if instanceof(c, "IsoDoor") then return U.try(c, "HasCurtains") == nil end
    return U.try(c, "getObjectIndex") == -1
end

Tool("remove_sheet", { params = { "x", "y", "z" }, fn = function(a, ctx, p)
    local x, y, z = xyz(a, p)
    local cur
    if x and y then
        for _, d in ipairs({ { 0, 0 }, { 1, 0 }, { 0, 1 }, { -1, 0 }, { 0, -1 } }) do
            local sq = P.square(x + d[1], y + d[2], z)
            if sq then
                local objs = sq:getObjects()
                for i = 0, objs:size() - 1 do
                    local c = curtainOf(objs:get(i))
                    if c then cur = c; break end
                end
            end
            if cur then break end
        end
    else
        local o = nearestObject(p, num(a.radius) or 8, function(o) return curtainOf(o) ~= nil end)
        cur = o and curtainOf(o)
    end
    if not cur then return "error", "no sheet or curtain on a window there" end
    local before = {}
    for _, it in ipairs(P.inventoryItems(p)) do before[it:getID()] = true end
    ISWorldObjectContextMenu.onRemoveCurtain(nil, cur, pnum(p))
    return L.actionJob(ctx, "remove_sheet", function(job, pl)
        if not curtainGone(cur) then return "failed", "sheet not removed (no free square next to it?)" end
        local got = U.array({})
        for _, it in ipairs(P.inventoryItems(pl)) do
            if not before[it:getID()] then got[#got + 1] = P.itemInfo(it, false) end
        end
        return "done", "took down: " .. (got[1] and tostring(got[1].name) or "sheet"), { items = got }
    end, "taking down a sheet", T("UI_PZBridge_StepRemoveSheet"))
end })

---------------------------------------------------------------------------
-- Наплечная сумка из простыни: рецепт MakeSheetSlingBag
-- (media/scripts/generated/recipes/recipes_tailoring.txt: 1 Base.Sheet ->
-- Base.Bag_SheetSlingBag, вместимость 10, носится на спине), затем надеть.
---------------------------------------------------------------------------

local BAG_TYPE = "Base.Bag_SheetSlingBag"

local function backItem(p)
    local ok, it = pcall(function() return p:getWornItems():getItem(ItemBodyLocation.BACK) end)
    if ok then return it end
    return nil
end

Tool("make_bag", { params = { "item_id" }, fn = function(a, ctx, p)
    local sheet, err = invItem(p, itemSpec(a) and a or { filter = { fullType = "Base.Sheet" } })
    if not sheet then return "error", "no sheet in the inventory (remove_sheet from a window, or look in bedrooms)" end
    if tostring(sheet:getFullType()) ~= "Base.Sheet" then return "error", "only a sheet (Base.Sheet) makes a sling bag" end
    local before = {}
    for _, it in ipairs(P.inventoryItems(p)) do before[it:getID()] = true end
    local r, e = startCraft(p, sheet, "MakeSheetSlingBag")
    if not r then return "error", e end
    local phase, bag = "craft", nil
    return L.actionJob(ctx, "make_bag", function(job, pl)
        if phase == "craft" then
            for _, it in ipairs(P.inventoryItems(pl)) do
                if not before[it:getID()] and tostring(it:getFullType()) == BAG_TYPE then bag = it; break end
            end
            if not bag then return "failed", "bag was not made" end
            if a.wear == false then return "done", "sheet sling bag made (not worn)", P.itemInfo(bag, false) end
            local back = backItem(pl)
            if back and not a.replace then
                return "done", "sheet sling bag made, not worn: the back slot holds " .. tostring(back:getDisplayName()) .. " (replace=true or wear to swap)", P.itemInfo(bag, false)
            end
            ISInventoryPaneContextMenu.wearItem(bag, pnum(pl))
            phase = "wear"
            return "continue"
        end
        if U.try(bag, "isEquipped") == true or U.try(pl, "isEquippedClothing", bag) == true or backItem(pl) == bag then
            return "done", "sheet sling bag made and worn on the back (capacity 10)", P.itemInfo(bag, false)
        end
        return "failed", "bag made but not worn", P.itemInfo(bag, false)
    end, "making a bag from a sheet", T("UI_PZBridge_StepMakeBag"))
end })

---------------------------------------------------------------------------
-- Батарейки из электроники.
--   радио, рации, телевизоры (DeviceData): ISDeviceBatteryAction (кнопка «Вынуть
--   батарейку» в окне радио, RWMPower:removeBattery);
--   фонарики и прочее с батарейкой: рецепт RemoveBattery (recipes_electrical.txt).
---------------------------------------------------------------------------

local function hasRecipe(p, it, name)
    for _, r in ipairs((itemRecipes(p, it))) do
        if recipeName(r) == name then return true end
    end
    return false
end

-- Радио и телевизоры в мире (IsoRadio, IsoTelevision наследуют IsoWaveSignal).
local function isWaveSignal(o)
    return instanceof(o, "IsoWaveSignal") or instanceof(o, "IsoRadio") or instanceof(o, "IsoTelevision")
end

local function batteryTarget(p, it, includeEmpty)
    local dd = U.try(it, "getDeviceData")
    if dd then
        if U.try(dd, "getIsBatteryPowered") == true and U.try(dd, "getHasBattery") == true
            and (includeEmpty or (U.try(dd, "getPower") or 0) > 0.01) then
            return { kind = "device", item = it, dd = dd, name = tostring(it:getDisplayName()) }
        end
        return nil
    end
    local tagged = (ItemTag and ItemTag.FLASHLIGHT and U.try(it, "hasTag", ItemTag.FLASHLIGHT) == true)
        or (ItemTag and ItemTag.USES_BATTERY and U.try(it, "hasTag", ItemTag.USES_BATTERY) == true)
    if tagged and (includeEmpty or (U.try(it, "getCurrentUsesFloat") or 0) > 0) and hasRecipe(p, it, "RemoveBattery") then
        return { kind = "craft", item = it, name = tostring(it:getDisplayName()) }
    end
    return nil
end

local function queueBattery(p, t)
    if t.kind == "craft" then
        local r, e = startCraft(p, t.item, "RemoveBattery")
        return r ~= nil, e
    end
    local param
    if t.kind == "world" then
        if not luautils.walkAdj(p, t.obj:getSquare(), true) then return false, "cannot reach " .. t.name end
        param = t.obj:getSquare()
    else
        ISInventoryPaneContextMenu.transferIfNeeded(p, t.item)
        param = t.item:getID()
    end
    local act = ISDeviceBatteryAction:new(p, true, nil, param)
    -- предмет ещё в сумке: действие само не найдёт его данные, подставляем
    if not act.deviceData then act.deviceData = t.dd end
    ISTimedActionQueue.add(act)
    return true
end

Tool("take_batteries", { params = { "item_id", "radius" }, fn = function(a, ctx, p)
    local targets = {}
    local inc = a.include_empty == true
    if a.item_id or a.filter or a.fullType then
        local it, err = invItem(p, a)
        if not it then return "error", err end
        local t = batteryTarget(p, it, true)
        if not t then return "error", tostring(it:getDisplayName()) .. " has no battery to take out" end
        targets[1] = t
    else
        for _, it in ipairs(P.inventoryItems(p)) do
            local t = batteryTarget(p, it, inc)
            if t then targets[#targets + 1] = t end
        end
        local r = num(a.radius)
        if r and r > 0 then
            P.eachSquare(p:getX(), p:getY(), p:getZ(), U.clamp(r, 1, 15), function(sq)
                local objs = sq:getObjects()
                for i = 0, objs:size() - 1 do
                    local o = objs:get(i)
                    if isWaveSignal(o) then
                        local dd = U.try(o, "getDeviceData")
                        if dd and U.try(dd, "getIsBatteryPowered") == true and U.try(dd, "getHasBattery") == true
                            and (inc or (U.try(dd, "getPower") or 0) > 0.01) then
                            targets[#targets + 1] = { kind = "world", obj = o, dd = dd, name = tostring(P.objectName(o)) }
                        end
                    end
                end
            end)
        end
    end
    if #targets == 0 then return "error", "no electronics with a charged battery (radio, walkie-talkie, flashlight) in the inventory" .. (num(a.radius) and " or nearby" or "") end
    local state = { i = 0, done = U.array({}), failed = U.array({}) }
    local beforeBat = p:getInventory():getItemCount("Base.Battery", true)
    local function queueNext(pl)
        while state.i < #targets do
            state.i = state.i + 1
            local t = targets[state.i]
            local ok = queueBattery(pl, t)
            if ok then state.done[#state.done + 1] = t.name; return true end
            state.failed[#state.failed + 1] = t.name
        end
        return false
    end
    if not queueNext(p) then return "error", "could not start taking batteries out" end
    return L.actionJob(ctx, "take_batteries", function(job, pl)
        if queueNext(pl) then return "continue" end
        local got = pl:getInventory():getItemCount("Base.Battery", true) - beforeBat
        local res = { from = state.done, failed = state.failed, batteries = got }
        if got <= 0 then return "failed", "no batteries came out", res end
        return "done", "took out " .. got .. " batteries from " .. table.concat(state.done, ", "), res
    end, "taking out batteries", T("UI_PZBridge_StepBattery"))
end })

---------------------------------------------------------------------------
-- Вылить содержимое ёмкости: ISFluidContainerMenu.emptyFluidContainer
-- (пункт «Жидкость > Вылить», ISFluidEmptyAction).
---------------------------------------------------------------------------

Tool("empty_fluid", { params = { "item_id" }, fn = function(a, ctx, p)
    if not itemSpec(a) then return "error", "item_id required" end
    local it, err = invItem(p, a)
    if not it then return "error", err end
    local fc = U.try(it, "getFluidContainer")
    if not fc then return "error", "not a fluid container" end
    if U.try(fc, "isEmpty") == true then return "ok", "already empty" end
    if U.try(fc, "canPlayerEmpty") == false then return "error", "this container cannot be emptied" end
    local fi = P.fluidInfo(it) or {}
    if fi.water and not fi.tainted and not fi.poison and a.force ~= true then
        return "error", "it holds clean drinking water: force=true to pour it out anyway"
    end
    local nm = tostring(it:getDisplayName())
    local what = tostring(fi.fluid or "?")
    ISFluidContainerMenu.emptyFluidContainer(p, fc)
    return L.actionJob(ctx, "empty_fluid", function(job, pl)
        if U.try(fc, "isEmpty") == true then return "done", "poured out " .. what .. " from " .. nm, P.itemInfo(it, false) end
        return "failed", "not emptied"
    end, "pouring out " .. nm, T("UI_PZBridge_StepEmpty", nm))
end })

---------------------------------------------------------------------------
-- Составные блюда (evolved recipes): RecipeManager.getEvolvedRecipe и
-- ISInventoryPaneContextMenu.onAddItemInEvoRecipe (ISAddItemInRecipe), как пункт
-- меню «Салат/Суп > Добавить ...». Первое добавление в пустую основу (миска,
-- кастрюля с водой) создаёт новое блюдо, дальше добавляем уже в него.
---------------------------------------------------------------------------

local function evoRecipes(p, base)
    local containers = ISInventoryPaneContextMenu.getContainers(p)
    local ok, list = pcall(RecipeManager.getEvolvedRecipe, base, p, containers, true)
    local out = {}
    if ok and list then
        for i = 0, list:size() - 1 do out[#out + 1] = list:get(i) end
    end
    return out, containers
end

local function evoName(r)
    return tostring(U.try(r, "getUntranslatedName") or U.try(r, "getName") or "?")
end

local function typeMatches(ft, short)
    short = tostring(short or "")
    if short == "" then return false end
    return ft == short or ft == ("Base." .. short) or string.match(ft, "%.([^%.]+)$") == short
end

-- Основа блюда: уже начатое блюдо или пустая посуда, указанная как baseItem рецепта.
local function isDishBase(p, it)
    for _, r in ipairs((evoRecipes(p, it))) do
        if U.try(r, "isResultItem", it) == true then return r end
        if not instanceof(it, "Food") and typeMatches(tostring(it:getFullType()), U.try(r, "getBaseItem")) then return r end
    end
    return nil
end

local function isAutoIngredient(x)
    if not instanceof(x, "Food") then return false end
    if U.try(x, "isSpice") == true or U.try(x, "isRotten") == true then return false end
    if U.try(x, "isbDangerousUncooked") == true and U.try(x, "isCooked") ~= true then return false end
    local offMax = U.try(x, "getOffAgeMax") or 1000000000
    return offMax < 1000000
end

Tool("cook_combine", { params = { "base_id", "ingredients", "recipe" }, fn = function(a, ctx, p)
    local base
    if num(a.base_id) then
        base = invItem(p, { item_id = num(a.base_id) })
        if not base then return "error", "base item " .. tostring(a.base_id) .. " not in the inventory" end
    elseif a.base then
        base = invItem(p, { what = a.base }, function(x) return isDishBase(p, x) ~= nil end)
        if not base then return "error", "no dish base matching " .. tostring(a.base) end
    else
        for _, it in ipairs(P.inventoryItems(p)) do
            if isDishBase(p, it) then base = it; break end
        end
        if not base then return "error", "no dish base in the inventory (bowl, plate, pot or saucepan with water, a started salad or soup); give base_id" end
    end
    local recipes, containers = evoRecipes(p, base)
    if #recipes == 0 then return "error", tostring(base:getDisplayName()) .. " is not a base for any dish" end
    local recipe
    if a.recipe then
        for _, r in ipairs(recipes) do
            if string.lower(evoName(r)) == string.lower(tostring(a.recipe)) or string.lower(tostring(U.try(r, "getName"))) == string.lower(tostring(a.recipe)) then recipe = r; break end
        end
        if not recipe then
            local names = {}
            for _, r in ipairs(recipes) do names[#names + 1] = evoName(r) end
            return "error", "recipe " .. tostring(a.recipe) .. " not available for this base; available: " .. table.concat(names, ", ")
        end
    else
        recipe = recipes[1]
    end
    local okUse, usable = pcall(recipe.getItemsCanBeUse, recipe, p, base, containers)
    if not okUse or not usable then return "error", "cannot list ingredients" end
    local can = {}
    for i = 0, usable:size() - 1 do
        local x = usable:get(i)
        if x ~= base then can[#can + 1] = x end
    end
    local queue = {}
    if type(a.ingredients) == "table" then
        for _, id in ipairs(a.ingredients) do
            local found
            for _, x in ipairs(can) do if x:getID() == num(id) then found = x; break end end
            if not found then return "error", "ingredient " .. tostring(id) .. " cannot go into " .. evoName(recipe) end
            queue[#queue + 1] = found
        end
    else
        -- auto: свежие скоропортящиеся продукты, сначала те, что испортятся раньше
        for _, x in ipairs(can) do if isAutoIngredient(x) then queue[#queue + 1] = x end end
        table.sort(queue, function(x, y)
            return ((U.try(x, "getOffAgeMax") or 0) - (U.try(x, "getAge") or 0)) < ((U.try(y, "getOffAgeMax") or 0) - (U.try(y, "getAge") or 0))
        end)
        local seen, uniq = {}, {}
        for _, x in ipairs(queue) do
            local ft = tostring(x:getFullType())
            if not seen[ft] then seen[ft] = true; uniq[#uniq + 1] = x end
        end
        queue = uniq
    end
    local limit = num(a.max) or math.max(1, math.min((U.try(recipe, "getMaxItems") or 6), 6))
    while #queue > limit do table.remove(queue) end
    if #queue == 0 then return "error", "no suitable ingredients for " .. evoName(recipe) .. " (auto takes only fresh perishable food; pass ingredients=[ids])" end
    local resultType = tostring(U.try(recipe, "getFullResultItem") or "")
    local state = { i = 0, cur = base, added = U.array({}), ids = nil }
    local function snapshot(pl)
        local ids = {}
        for _, it in ipairs(P.inventoryItems(pl)) do
            if tostring(it:getFullType()) == resultType then ids[it:getID()] = true end
        end
        return ids
    end
    local function refreshBase(pl)
        if not state.ids then return end
        for _, it in ipairs(P.inventoryItems(pl)) do
            if tostring(it:getFullType()) == resultType and not state.ids[it:getID()] then state.cur = it; return end
        end
    end
    local function queueNext(pl)
        refreshBase(pl)
        while state.i < #queue do
            state.i = state.i + 1
            local ing = queue[state.i]
            if ing:getContainer() then
                state.ids = snapshot(pl)
                ISInventoryPaneContextMenu.onAddItemInEvoRecipe(recipe, state.cur, ing, pnum(pl))
                state.added[#state.added + 1] = tostring(ing:getDisplayName())
                return true
            end
        end
        return false
    end
    queueNext(p)
    local rn = evoName(recipe)
    return L.actionJob(ctx, "cook_combine", function(job, pl)
        if queueNext(pl) then return "continue" end
        local dish = state.cur
        local res = { dish = dish and P.itemInfo(dish, false) or nil, added = state.added, recipe = rn }
        if dish and U.try(recipe, "isCookable") == true and U.try(dish, "isCooked") ~= true then
            res.needs_cooking = true
        end
        local msg = rn .. ": added " .. #state.added .. " (" .. table.concat(state.added, ", ") .. ")"
        if res.needs_cooking then msg = msg .. "; it still needs cooking (put it on a lit stove or campfire)" end
        return "done", msg, res
    end, "cooking " .. rn, T("UI_PZBridge_StepCookCombine", rn))
end })

---------------------------------------------------------------------------
-- Собирательство B42: ISSearchManager (клавиша режима поиска). Найденное -
-- значки forageIcons; подбор как двойной клик по значку: ISForageIcon:doForage
-- (подход и ISForageAction).
---------------------------------------------------------------------------

local function forageManager(p)
    if not ISSearchManager or not ISSearchManager.getManager then return nil end
    return ISSearchManager.getManager(p)
end

local function forageSeen(p, mgr, radius)
    local out = {}
    for id, icon in pairs(mgr.forageIcons or {}) do
        if icon and U.try(icon, "getIsSeen") == true and icon.xCoord then
            local d = U.dist(icon.xCoord + 0.5, icon.yCoord + 0.5, p:getX(), p:getY())
            if d <= radius then
                local name = "unknown"
                if icon.identified and icon.itemObj then name = tostring(U.try(icon.itemObj, "getDisplayName") or icon.itemType) end
                out[#out + 1] = { icon = icon, id = icon.iconID or id, x = icon.xCoord, y = icon.yCoord, z = icon.zCoord,
                    type = icon.identified and icon.itemType or nil, name = name, dist = U.round(d, 1) }
            end
        end
    end
    table.sort(out, function(x, y) return x.dist < y.dist end)
    return out
end

local function forageStrip(list)
    local out = U.array({})
    for _, e in ipairs(list) do
        out[#out + 1] = { id = e.id, x = e.x, y = e.y, z = e.z, type = e.type, name = e.name, dist = e.dist }
    end
    return out
end

Tool("forage", { kind = "control", params = { "mode", "seconds" }, fn = function(a, ctx, p)
    local mgr = forageManager(p)
    if not mgr then return "error", "foraging is not available" end
    local mode = tostring(a.mode or a.value or "list")
    local radius = num(a.radius) or 20
    if mode == "off" then
        mgr:toggleSearchMode(false)
        return "ok", "search mode off"
    end
    if mode == "on" then
        if not mgr.isSearchMode then mgr:toggleSearchMode(true) end
        if not mgr.isSearchMode then return "error", "search mode cannot be on now (driving, sprinting, aiming or in the tutorial)" end
    end
    local secs = num(a.seconds)
    if mode == "on" and secs and secs > 0 then
        local g = L.mergeGuard(a)
        local job = { name = "forage", step = "foraging", stepUI = T("UI_PZBridge_StepForage") }
        local endMs = U.nowMs() + math.min(secs, 600) * 1000
        job.update = function(job, player, now)
            local t = P.threat(player, g)
            if t.danger then return "interrupted", "threat nearby", { found = forageStrip(forageSeen(player, mgr, radius)) } end
            if now >= endMs then
                local list = forageStrip(forageSeen(player, mgr, radius))
                return "done", #list .. " things spotted", { found = list, search_mode = mgr.isSearchMode == true }
            end
            return nil
        end
        PZBridge.startJob(job, ctx)
        return "running", "foraging for " .. secs .. " s"
    end
    local list = forageStrip(forageSeen(p, mgr, radius))
    return "ok", #list .. " things spotted" .. (mgr.isSearchMode and "" or " (search mode is off)"), { found = list, search_mode = mgr.isSearchMode == true }
end })

Tool("forage_pick", { params = { "id", "max" }, fn = function(a, ctx, p)
    local mgr = forageManager(p)
    if not mgr then return "error", "foraging is not available" end
    if not mgr.isSearchMode then mgr:toggleSearchMode(true) end
    if not mgr.isSearchMode then return "error", "search mode cannot be on now (driving, sprinting or aiming)" end
    local radius = num(a.radius) or 15
    local maxN = num(a.max) or (a.id and 1 or 10)
    local picked, tried = U.array({}), {}
    local function queueNext(pl)
        if #picked >= maxN then return false end
        for _, e in ipairs(forageSeen(pl, mgr, radius)) do
            if not tried[e.id] and (a.id == nil or tostring(e.id) == tostring(a.id)) then
                tried[e.id] = true
                local ok = pcall(e.icon.doForage, e.icon, nil, nil, nil, pl:getInventory())
                if ok and P.isBusy(pl) then
                    picked[#picked + 1] = { id = e.id, name = e.name, x = e.x, y = e.y }
                    return true
                end
            end
        end
        return false
    end
    local before = #P.inventoryItems(p)
    if not queueNext(p) then
        return "error", a.id and ("forage spot " .. tostring(a.id) .. " is not visible now") or "nothing spotted within " .. radius .. " tiles (forage mode=on and walk around first)"
    end
    return L.actionJob(ctx, "forage_pick", function(job, pl)
        if queueNext(pl) then return "continue" end
        local got = #P.inventoryItems(pl) - before
        return "done", "picked up " .. #picked .. " spots, " .. got .. " items", { picked = picked, items_gained = got }
    end, "foraging", T("UI_PZBridge_StepForage"))
end })

---------------------------------------------------------------------------
-- Свет: ISToggleLightAction через ISWorldObjectContextMenu.onToggleLight.
---------------------------------------------------------------------------

Tool("light", { params = { "value", "scope" }, fn = function(a, ctx, p)
    local v = tostring(a.value or a.mode or "on")
    local want = (v == "on" or v == "true" or v == "1")
    local scope = a.scope or "room"
    local list, err = lightSwitches(p, scope, num(a.radius) or 20, num(a.x), num(a.y), num(a.z))
    if err then return "error", err end
    if #list == 0 then return "error", "no light switches " .. ((a.x and "on that square") or ("in this " .. scope)) end
    local r = toggleLights(p, want, list)
    if r.queued == 0 then
        if r.no_power > 0 and want then return "error", "no power for the lights (" .. r.no_power .. " switches): the grid is off, use a flashlight or a generator", r end
        return "ok", "lights already " .. (want and "on" or "off"), r
    end
    return L.actionJob(ctx, "light", function(job, pl)
        local okN = 0
        for _, o in ipairs(list) do if (U.try(o, "isActivated") == true) == want then okN = okN + 1 end end
        r.now_ok = okN
        return "done", "lights " .. (want and "on" or "off") .. ": " .. okN .. "/" .. #list .. (r.no_power > 0 and (", no power " .. r.no_power) or ""), r
    end, "switching lights", T("UI_PZBridge_StepLight"))
end })

---------------------------------------------------------------------------
-- Радио: ISRadioAction "ToggleOnOff" и "SetChannel" (как кнопки окна радио).
-- Аварийное вещание (Automated Emergency Broadcast System) - DynamicRadio,
-- частота случайная в мире (88-108 МГц), берём её из DynamicRadio.channels.
---------------------------------------------------------------------------

local function emergencyFreq()
    local function pick(list)
        if type(list) ~= "table" then return nil end
        for _, c in ipairs(list) do
            if type(c) == "table" and c.category == "Emergency" and type(c.freq) == "number" then return c.freq end
        end
        return nil
    end
    local f = DynamicRadio and pick(DynamicRadio.channels)
    if f then return f end
    local md = getGameTime() and getGameTime():getModData()
    return md and pick(md.dynamicRadio)
end

local function parseFreq(ch)
    if ch == nil then return nil end
    if tostring(ch) == "emergency" then return emergencyFreq(), "emergency" end
    local n = num(ch)
    if not n then return nil end
    -- 91.2 (МГц) -> 91200; TV-каналы и частоты в кГц как есть
    if n < 200 then n = math.floor(n * 1000 + 0.5) end
    return math.floor(n)
end

-- Канал по названию («life» -> Life and Living): перебрать частоты устройства
-- и спросить у игры имя канала на каждой.
local function findChannelByName(dd, text)
    local zr = getZomboidRadio and getZomboidRadio()
    if not zr then return nil end
    local mn = U.try(dd, "getMinChannelRange") or 0
    local mx = U.try(dd, "getMaxChannelRange") or 0
    if mx < mn then return nil end
    local step = (mx - mn <= 2000) and 1 or 100
    local want = (string.gsub(string.lower(tostring(text)), "[^%w]", ""))
    for f = mn, mx, step do
        local n = U.try(zr, "getChannelName", f)
        if n then
            local nn = (string.gsub(string.lower(tostring(n)), "[^%w]", ""))
            if nn ~= "" and string.find(nn, want, 1, true) then return f, tostring(n) end
        end
    end
    return nil
end

local function findRadio(p, a)
    if a.tv then
        local o = nearestObject(p, num(a.radius) or 15, function(o)
            local dd = isWaveSignal(o) and U.try(o, "getDeviceData")
            return dd ~= nil and U.try(dd, "getIsTelevision") == true
        end)
        if o then return { device = o, dd = o:getDeviceData(), name = tostring(P.objectName(o)), kind = "world" } end
        return nil, "no TV nearby"
    end
    if a.item_id then
        local it = invItem(p, a)
        local dd = it and U.try(it, "getDeviceData")
        if not dd then return nil, "item " .. tostring(a.item_id) .. " is not a radio" end
        return { device = it, dd = dd, name = tostring(it:getDisplayName()), kind = "item" }
    end
    local v = p:getVehicle()
    if v and a.vehicle ~= false then
        local part = U.try(v, "getPartById", "Radio")
        local dd = part and U.try(part, "getDeviceData")
        if dd and U.try(part, "getInventoryItem") then return { device = part, dd = dd, name = "vehicle radio", kind = "vehicle" } end
    end
    for _, it in ipairs(P.inventoryItems(p)) do
        local dd = instanceof(it, "Radio") and U.try(it, "getDeviceData")
        if dd and U.try(dd, "getIsTelevision") ~= true then return { device = it, dd = dd, name = tostring(it:getDisplayName()), kind = "item" } end
    end
    local o = nearestObject(p, num(a.radius) or 10, function(o)
        return isWaveSignal(o) and U.try(o, "getDeviceData") ~= nil
    end)
    if o then return { device = o, dd = o:getDeviceData(), name = tostring(P.objectName(o)), kind = "world" } end
    return nil, "no radio in the inventory, in the vehicle or nearby"
end

Tool("radio", { params = { "value", "channel", "tv" }, fn = function(a, ctx, p)
    local r, err = findRadio(p, a)
    if not r then return "error", err end
    local dd = r.dd
    local v = tostring(a.value or a.mode or "on")
    local want = not (v == "off" or v == "false" or v == "0")
    local freq, label
    if want and a.channel then
        freq, label = parseFreq(a.channel)
        if not freq and label ~= "emergency" then
            freq, label = findChannelByName(dd, a.channel)
            if not freq then return "error", "no channel named " .. tostring(a.channel) .. " on " .. r.name .. " (no broadcast or no power)" end
        end
        if not freq and label == "emergency" then return "error", "the emergency broadcast frequency of this world is not known yet (DynamicRadio not loaded)" end
        if not freq then return "error", "unknown channel " .. tostring(a.channel) .. " (number in kHz like 91200, MHz like 91.2, or emergency)" end
        local mn, mx = U.try(dd, "getMinChannelRange"), U.try(dd, "getMaxChannelRange")
        if mn and mx and (freq < mn or freq > mx) then
            return "error", r.name .. " tunes " .. mn .. ".." .. mx .. ", channel " .. freq .. " is out of range"
        end
    end
    local on = U.try(dd, "getIsTurnedOn") == true
    if want and not on then
        local powered = (U.try(dd, "getIsBatteryPowered") == true and (U.try(dd, "getPower") or 0) > 0) or U.try(dd, "canBePoweredHere") == true
        if not powered then return "error", r.name .. " has no power (dead or missing battery, or no electricity)" end
    end
    if r.kind == "world" and not luautils.walkAdj(p, r.device:getSquare(), true) then return "error", "cannot reach " .. r.name end
    local queued = 0
    if want ~= on then
        ISTimedActionQueue.add(ISRadioAction:new("ToggleOnOff", p, r.device))
        queued = queued + 1
    end
    if want and freq and U.try(dd, "getChannel") ~= freq then
        ISTimedActionQueue.add(ISRadioAction:new("SetChannel", p, r.device, freq))
        queued = queued + 1
    end
    local function info()
        local ch = U.try(dd, "getChannel")
        local cname = ch and getZomboidRadio and U.try(getZomboidRadio(), "getChannelName", ch) or nil
        return { device = r.name, on = U.try(dd, "getIsTurnedOn") == true, channel = ch, channel_name = cname and tostring(cname) or nil,
                 power = U.round(U.try(dd, "getPower") or 0, 2), emergency_freq = emergencyFreq() }
    end
    if queued == 0 then return "ok", r.name .. " already " .. (want and "on" or "off"), info() end
    return L.actionJob(ctx, "radio", function(job, pl)
        local inf = info()
        if inf.on ~= want then return "failed", "radio did not switch " .. (want and "on" or "off"), inf end
        if want and freq and inf.channel ~= freq then return "failed", "could not tune to " .. tostring(freq), inf end
        local msg = r.name .. (want and (" on, channel " .. tostring(inf.channel)) or " off")
        if label == "emergency" then msg = msg .. " (emergency broadcast)" end
        return "done", msg, inf
    end, "tuning the radio", T("UI_PZBridge_StepRadio"))
end })

---------------------------------------------------------------------------
-- Старые позиционные имена
---------------------------------------------------------------------------

Tool("walk", { params = { "x", "y", "z", "mode" }, fn = function(a, ctx, p) return PZBridge.tools.move_to.fn(a, ctx, p) end })
Tool("walk_rel", { params = { "dx", "dy", "mode" }, fn = function(a, ctx, p) return PZBridge.tools.move_rel.fn(a, ctx, p) end })

return PZBridge.tools
