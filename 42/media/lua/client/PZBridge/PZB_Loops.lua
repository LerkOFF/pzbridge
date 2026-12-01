-- PZBridge: циклы, которым нужна реакция быстрее, чем думает агент.
-- move_to (с режимом движения по угрозе и открытием дверей), search, fight, flee, wait.
-- Все циклы работают через ванильные timed actions и очередь ISTimedActionQueue.

require "PZBridge/PZB_Percept"
require "TimedActions/ISBaseTimedAction"
require "TimedActions/ISTimedActionQueue"
require "TimedActions/WalkToTimedAction"
require "TimedActions/ISClimbOverFence"

local U = PZBridge.U
local S = PZBridge.S
local P = PZBridge.P
local T = PZBridge.T
PZBridge.L = PZBridge.L or {}
local L = PZBridge.L

-- Режим движения для окна: walk/sneak/run/sprint -> перевод.
local MODE_KEYS = { walk = "UI_PZBridge_Mode_walk", sneak = "UI_PZBridge_Mode_sneak",
                    run = "UI_PZBridge_Mode_run", sprint = "UI_PZBridge_Mode_sprint" }
function L.modeName(m)
    local k = MODE_KEYS[tostring(m)]
    if k then return T(k) end
    return tostring(m)
end

---------------------------------------------------------------------------
-- Ходьба с принудительным бегом. Бег и спринт у IsoPlayer каждый кадр
-- выставляются из ввода игрока, поэтому повторяем setRunning/setSprinting
-- в update() действия (оно вызывается каждый кадр, пока действие идёт).
---------------------------------------------------------------------------

PZBWalkAction = ISWalkToTimedAction:derive("PZBWalkAction")

function PZBWalkAction:update()
    local m = S.moveMode
    if m == "run" then
        pcall(self.character.setRunning, self.character, true)
    elseif m == "sprint" then
        pcall(self.character.setSprinting, self.character, true)
        pcall(self.character.setRunning, self.character, true)
    end
    ISWalkToTimedAction.update(self)
end

function PZBWalkAction:new(character, location)
    local o = ISWalkToTimedAction.new(self, character, location)
    return o
end

---------------------------------------------------------------------------
-- Перелезание через забор: ванильный ISClimbOverFence (как пункт меню
-- «Перелезть через»), наследник только запоминает, откуда и куда лезли,
-- чтобы проверить результат.
---------------------------------------------------------------------------

PZBClimbOverFence = ISClimbOverFence:derive("PZBClimbOverFence")

function PZBClimbOverFence:perform()
    local sq = self.character:getCurrentSquare()
    S.fenceClimb = { x = sq and sq:getX(), y = sq and sq:getY(), z = sq and sq:getZ(),
                     dir = tostring(self:getFacingDirection()), ms = U.nowMs() }
    ISClimbOverFence.perform(self)
end

function PZBClimbOverFence:new(character, item, direction)
    return ISClimbOverFence.new(self, character, item, direction)
end

local FENCE_DIRS = { { 0, -1, "N" }, { 0, 1, "S" }, { 1, 0, "E" }, { -1, 0, "W" } }

-- Забор на краю клетки игрока в сторону цели (tx, ty): низкий (getHoppableTo)
-- или, если allowTall, высокий (getWallHoppableTo). Возвращает объект и направление.
function L.fenceToward(player, tx, ty, allowTall)
    local psq = player:getCurrentSquare()
    if not psq then return nil end
    local px, py, pz = psq:getX(), psq:getY(), psq:getZ()
    local d0 = U.dist(px + 0.5, py + 0.5, tx + 0.5, ty + 0.5)
    local best, bestD, bestDir, bestTall
    for _, d in ipairs(FENCE_DIRS) do
        local n = P.square(px + d[1], py + d[2], pz)
        if n then
            local o = U.try(psq, "getHoppableTo", n)
            local tall = false
            if not o and allowTall then
                o = U.try(psq, "getWallHoppableTo", n)
                tall = o ~= nil
            end
            if o and U.try(o, "isTallHoppable") == true then tall = true end
            if o and (allowTall or not tall) then
                local dn = U.dist(n:getX() + 0.5, n:getY() + 0.5, tx + 0.5, ty + 0.5)
                if dn < d0 - 0.3 and (not bestD or dn < bestD) then best, bestD, bestDir, bestTall = o, dn, d[3], tall end
            end
        end
    end
    return best, bestDir, bestTall
end

---------------------------------------------------------------------------
-- Предохранитель (guard): проверка здоровья, крови, выносливости, толпы.
---------------------------------------------------------------------------

-- g - таблица порогов (вызов перекрывает глобальные).
-- Возвращает причину (англ., для агента) и её перевод для игрока, или nil.
function L.guardReason(player, g, threat, weaponNeeded)
    local bd = player:getBodyDamage()
    local hp = U.try(bd, "getOverallBodyHealth") or 100
    if g.hp_min and hp < g.hp_min then
        return "low health " .. math.floor(hp), T("UI_PZBridge_GuardLowHp", math.floor(hp))
    end
    local bleed = U.try(bd, "getNumPartsBleeding") or 0
    if g.bleeding_max and bleed > g.bleeding_max then
        return "heavy bleeding (" .. bleed .. " parts)", T("UI_PZBridge_GuardBleeding", bleed)
    end
    local endu = 1
    if CharacterStat then endu = U.try(player:getStats(), "get", CharacterStat.ENDURANCE) or 1 end
    if g.endurance_min and endu < g.endurance_min then
        return "out of breath, endurance " .. U.round(endu, 2), T("UI_PZBridge_GuardBreath", U.round(endu, 2))
    end
    if g.crowd_max and threat and threat.crowd > g.crowd_max then
        return "too many zombies nearby (" .. threat.crowd .. ")", T("UI_PZBridge_GuardCrowd", threat.crowd)
    end
    return nil
end

function L.mergeGuard(p)
    local g = U.shallowCopy(PZBridge.guard)
    if type(p) == "table" then
        for k, v in pairs(p) do
            if g[k] ~= nil and type(v) == type(g[k]) then g[k] = v end
        end
    end
    return g
end

---------------------------------------------------------------------------
-- Mover: доводит игрока до клетки, переподаёт путь, открывает двери.
---------------------------------------------------------------------------

local Mover = {}
Mover.__index = Mover

-- opts: mode (auto|walk|sneak|run|sprint), adjacent (идти к соседней свободной клетке),
--       arrive (дистанция прибытия), open_doors (true по умолчанию)
function L.newMover(tx, ty, tz, opts)
    opts = opts or {}
    local m = setmetatable({}, Mover)
    m.tx, m.ty, m.tz = math.floor(tx), math.floor(ty), math.floor(tz or 0)
    m.mode = opts.mode or "auto"
    m.adjacent = opts.adjacent == true
    m.arrive = opts.arrive or 1.0
    m.openDoors = opts.open_doors ~= false
    m.allowGlass = opts.allow_glass == true
    -- дверь заперта или окно ближе: входить через окно
    m.windows = opts.use_windows ~= false
    -- вошёл в здание, а рядом зомби: закрыть за собой дверь или окно
    m.closeBehind = opts.close_behind ~= false
    m.closeRadius = opts.close_radius or 25
    -- путь упёрся в низкий забор: перелезть (как игрок), не больше 4 раз за путь
    m.climbFences = opts.climb_fences ~= false
    m.fenceClimbs = 0
    m.repaths = 0
    m.maxRepaths = opts.max_repaths or 5
    m.state = "init"
    m.lastMoveMs = U.nowMs()
    m.doorsOpened = 0
    return m
end

function Mover:dest(player)
    local sq = P.square(self.tx, self.ty, self.tz)
    if not sq then
        -- цель ещё не подгружена: идти к промежуточной точке по прямой (до 35 клеток)
        local px, py = player:getX(), player:getY()
        local dx, dy = self.tx - px, self.ty - py
        local d = math.sqrt(dx * dx + dy * dy)
        for step = 35, 10, -5 do
            if step < d then
                -- промежуточная точка на уровне цели (из подвала тоже: путь сам поднимется по лестнице)
                local wx, wy = math.floor(px + dx / d * step), math.floor(py + dy / d * step)
                local wsq = P.square(wx, wy, self.tz) or P.square(wx, wy, math.floor(player:getZ()))
                if wsq then
                    if U.try(wsq, "isFree", false) then self.waypoint = true; return wsq end
                    local adj = AdjacentFreeTileFinder.Find(wsq, player)
                    if adj then self.waypoint = true; return adj end
                end
            end
        end
        return nil, "square not loaded (too far)"
    end
    self.waypoint = false
    if self.adjacent or not U.try(sq, "isFree", false) then
        local adj = AdjacentFreeTileFinder.Find(sq, player)
        if adj then return adj end
        if self.adjacent then return nil, "no free square next to the target" end
    end
    return sq
end

function Mover:distLeft(player)
    if self.destSq then
        return U.dist(self.destSq:getX() + 0.5, self.destSq:getY() + 0.5, player:getX(), player:getY())
    end
    return U.dist(self.tx + 0.5, self.ty + 0.5, player:getX(), player:getY())
end

function Mover:arrived(player)
    if self.waypoint then return false end
    if math.abs(player:getZ() - self.tz) >= 1 and not self.adjacent then return false end
    if self.destSq then
        local d = self:distLeft(player)
        if d <= math.max(0.75, self.arrive) then return true end
    end
    local d0 = U.dist(self.tx + 0.5, self.ty + 0.5, player:getX(), player:getY())
    if self.adjacent then
        local psq = player:getCurrentSquare()
        local tsq = P.square(self.tx, self.ty, self.tz)
        if psq and tsq and d0 < 1.7 and U.try(psq, "canReachTo", tsq) and math.abs(player:getZ() - self.tz) < 1 then
            return true
        end
        return false
    end
    return d0 <= self.arrive
end

-- Цель в здании, а персонаж снаружи: попробовать войти через ближайшее окно этого здания.
function Mover:tryWindow(player)
    if not self.windows then return false end
    local tsq = getCell():getGridSquare(self.tx, self.ty, self.tz)
    local B = tsq and tsq:getBuilding()
    local psq = player:getCurrentSquare()
    if not B or (psq and psq:getBuilding() == B) then return false end
    self.targetB = B
    local list = L.entryWindows(player, B, 25, self.triedWindows)
    for _, e in ipairs(list) do
        ISTimedActionQueue.clear(player)
        if L.queueWindowEntry(player, e.o) then
            self.window = e.o
            self.windowTries = 0
            self.climbTries = 0
            self.state = "window"
            self.lastMoveMs = U.nowMs()
            return true
        end
        self.triedWindows = self.triedWindows or {}
        self.triedWindows[e.o] = true
    end
    return false
end

function Mover:begin(player)
    local sq, err = self:dest(player)
    if not sq then return false, err end
    -- войти в здание: если окно заметно ближе любой незапертой двери (или дверей нет), лезть через окно
    if self.windows and self.state == "init" then
        local B = sq:getBuilding()
        local psq = player:getCurrentSquare()
        if B and psq and psq:getBuilding() ~= B then
            local door, dd = L.nearestOpenableDoor(player, B, 25)
            local wl = L.entryWindows(player, B, 25, nil)
            local w = wl[1]
            if w and (not door or w.d + 3 < dd) then
                self.destSq = sq
                if self:tryWindow(player) then return true end
            end
        end
    end
    self.destSq = sq
    ISTimedActionQueue.clear(player)
    local a = PZBWalkAction:new(player, sq)
    ISTimedActionQueue.add(a)
    self.action = a
    self.state = "moving"
    self.lastPos = { player:getX(), player:getY() }
    self.lastMoveMs = U.nowMs()
    return true
end

-- Выбрать фактический режим движения.
function Mover:applyMode(player, threat)
    local mode = self.mode
    if mode == "auto" then
        if threat == nil or threat.level == "none" then mode = "walk"
        elseif threat.level == "near" then
            if threat.seeing > 0 or threat.targeting > 0 then mode = "run" else mode = "sneak" end
        else mode = "run" end
    end
    self.current = mode
    if mode == "run" or mode == "sprint" then
        S.moveMode = mode
        pcall(player.setSneaking, player, false)
    else
        S.moveMode = nil
        pcall(player.setSneaking, player, mode == "sneak")
    end
    return mode
end

-- Закрытая дверь рядом (до 1.5 клетки), не запертая и не заколоченная.
-- Ключ двери для памяти (клетка + сторона).
function L.doorKey(o)
    local sq = o:getSquare()
    if not sq then return nil end
    return sq:getX() .. "," .. sq:getY() .. "," .. sq:getZ() .. (U.try(o, "getNorth") and "N" or "W")
end

-- Дверь, которую уже пробовали открыть и она не открылась: считаем запертой.
function L.isKnownLocked(o)
    local k = L.doorKey(o)
    local mem = PZBridge.mem()
    return k ~= nil and mem.lockedDoors ~= nil and mem.lockedDoors[k] ~= nil
end

function L.markLocked(o)
    local k = L.doorKey(o)
    if not k then return end
    local mem = PZBridge.mem()
    mem.lockedDoors = mem.lockedDoors or {}
    if not mem.lockedDoors[k] then
        mem.lockedDoors[k] = PZBridge.gameTimeStr()
        PZBridge.saveMemFile()
        local sq = o:getSquare()
        if P.isWindow(o) then
            PZBridge.event("window_stuck", { x = sq:getX(), y = sq:getY(), z = sq:getZ() },
                "window did not open after one try: stuck or locked, it can only be smashed (loud)")
        else
            PZBridge.event("door_locked", { x = sq:getX(), y = sq:getY(), z = sq:getZ() }, "door did not open after one try: treated as locked")
        end
    end
end

-- Закрытая запертая дверь вплотную в сторону цели (ванильный поиск пути ведёт
-- через двери, не зная о замке, и персонаж бесконечно дёргает ручку).
function L.lockedDoorAhead(player, tx, ty)
    local px, py = player:getX(), player:getY()
    local meT = U.dist(px, py, tx + 0.5, ty + 0.5)
    local found
    P.eachSquare(px, py, player:getZ(), 1, function(sq)
        local objs = sq:getObjects()
        for i = 0, objs:size() - 1 do
            local o = objs:get(i)
            if P.isDoor(o) and not U.try(o, "IsOpen") then
                local locked = U.try(o, "isLocked") == true or U.try(o, "isLockedByKey") == true or L.isKnownLocked(o)
                local cx, cy = sq:getX() + 0.5, sq:getY() + 0.5
                if locked and U.dist(cx, cy, px, py) <= 1.6 and U.dist(cx, cy, tx + 0.5, ty + 0.5) <= meT + 0.5 then
                    found = o
                    return "break"
                end
            end
        end
    end)
    return found
end

-- Здание, к которому относится окно (окно стоит на стене: здание по одну из сторон).
local function windowBuilding(w)
    local sq = w:getSquare()
    if not sq then return nil end
    local b = sq:getBuilding()
    if b then return b end
    local cell = getCell()
    local other = U.try(w, "getNorth") and cell:getGridSquare(sq:getX(), sq:getY() - 1, sq:getZ())
        or cell:getGridSquare(sq:getX() - 1, sq:getY(), sq:getZ())
    return other and other:getBuilding() or nil
end

-- Окна здания B, через которые можно попробовать залезть: не забаррикадированы,
-- не заклинили насовсем, не помечены заевшими; ближние к игроку первыми.
function L.entryWindows(player, B, radius, skip)
    local list = {}
    P.eachSquare(player:getX(), player:getY(), player:getZ(), radius or 20, function(sq)
        local objs = sq:getObjects()
        for i = 0, objs:size() - 1 do
            local o = objs:get(i)
            if P.isWindow(o) and windowBuilding(o) == B and not U.try(o, "isBarricaded")
                and U.try(o, "isPermaLocked") ~= true and not L.isKnownLocked(o)
                and not (skip and skip[o]) then
                list[#list + 1] = { o = o, d = U.dist(sq:getX() + 0.5, sq:getY() + 0.5, player:getX(), player:getY()) }
            end
        end
    end)
    table.sort(list, function(x, y) return x.d < y.d end)
    return list
end

-- Ближайшая незапертая (по знаниям) дверь здания B.
local function nearestOpenableDoor(player, B, radius)
    local best, bestD
    P.eachSquare(player:getX(), player:getY(), player:getZ(), radius or 20, function(sq)
        local objs = sq:getObjects()
        for i = 0, objs:size() - 1 do
            local o = objs:get(i)
            if P.isDoor(o) and not U.try(o, "isBarricaded") and U.try(o, "isLocked") ~= true
                and U.try(o, "isLockedByKey") ~= true and not L.isKnownLocked(o) then
                local ob = windowBuilding(o)
                if ob == B then
                    local d = U.dist(sq:getX() + 0.5, sq:getY() + 0.5, player:getX(), player:getY())
                    if not bestD or d < bestD then best, bestD = o, d end
                end
            end
        end
    end)
    return best, bestD
end
L.nearestOpenableDoor = nearestOpenableDoor

-- Поставить в очередь: подойти к окну, открыть (если закрыто и цело), убрать стекло
-- (если разбито), пролезть.
function L.queueWindowEntry(player, w)
    if not luautils.walkAdjWindowOrDoor(player, w:getSquare(), w) then return false end
    if U.try(w, "isSmashed") then
        if not U.try(w, "isGlassRemoved") then ISTimedActionQueue.add(ISRemoveBrokenGlass:new(player, w)) end
    elseif not U.try(w, "IsOpen") then
        -- сначала только открыть: «пролезть» игра проверяет сразу и выкинет, пока окно закрыто
        ISTimedActionQueue.add(ISOpenCloseWindow:new(player, w))
        return true
    end
    ISTimedActionQueue.add(ISClimbThroughWindow:new(player, w, 0))
    return true
end

-- Сторож для любой ходьбы (поиск, take, ванильный путь): персонаж стоит у
-- закрытой запертой двери и не двигается полсекунды - значит, дёргает её.
-- Дверь запоминается, путь обрывается (одна попытка на дверь).
local watch = { x = 0, y = 0, since = 0 }
function L.lockedDoorWatch(player, now)
    local busy, _, cur = P.isBusy(player)
    local px, py = player:getX(), player:getY()
    if U.dist(px, py, watch.x, watch.y) > 0.05 or not busy then
        watch.x, watch.y, watch.since = px, py, now
        return
    end
    if now - watch.since < 600 then return end
    local isWalk = cur and (string.find(tostring(cur), "Walk", 1, true) or string.find(tostring(cur), "PathFind", 1, true))
    if not isWalk then return end
    local found
    P.eachSquare(px, py, player:getZ(), 1, function(sq)
        local objs = sq:getObjects()
        for i = 0, objs:size() - 1 do
            local o = objs:get(i)
            if P.isDoor(o) and not U.try(o, "IsOpen") and (U.try(o, "isLocked") == true or U.try(o, "isLockedByKey") == true)
                and U.dist(sq:getX() + 0.5, sq:getY() + 0.5, px, py) <= 1.3 then
                found = o
                return "break"
            end
        end
    end)
    if found then
        L.markLocked(found)
        ISTimedActionQueue.clear(player)
        S.lockedBlockMs = now
        watch.since = now
        local fsq = found:getSquare()
        PZBridge.event("blocked_by_locked_door", { x = fsq:getX(), y = fsq:getY(), z = fsq:getZ() },
            "walk stopped at a locked door (one try)")
    end
end

-- Сторож сигнализации. Игра, запуская сигнализацию дома, снимает с него флаг alarmed.
-- Смена флага с true на false у дома рядом = сигнализация сработала: на звук
-- (около 600 клеток) сбегутся зомби со всей округи. Рефлекс: бросить дело,
-- убежать от дома, пометить его, не возвращаться.
local alarmCache = { list = nil, at = 0, state = {} }
function L.alarmWatch(player, now)
    local px, py = player:getX(), player:getY()
    if not alarmCache.list or now - alarmCache.at > 10000 then
        alarmCache.at = now
        alarmCache.list = {}
        local all = U.try(getWorld():getMetaGrid(), "getBuildings")
        if all then
            for i = 0, all:size() - 1 do
                local def = all:get(i)
                local cx, cy = (def:getX() + def:getX2()) / 2, (def:getY() + def:getY2()) / 2
                if U.dist(cx, cy, px, py) <= 60 then alarmCache.list[#alarmCache.list + 1] = def end
            end
        end
    end
    for _, def in ipairs(alarmCache.list) do
        local key = U.try(def, "getIDString") or tostring(U.try(def, "getID"))
        local now_al = U.try(def, "isAlarmed") == true
        local was = alarmCache.state[key]
        alarmCache.state[key] = now_al
        if was == true and now_al == false then
            local cx, cy = (def:getX() + def:getX2()) / 2, (def:getY() + def:getY2()) / 2
            local d = U.dist(cx, cy, px, py)
            if d <= 40 then
                local mem = PZBridge.mem()
                -- отметка временная: толпа со временем расходится, через ALARM_HOURS можно вернуться
                mem.alarmBuildings = mem.alarmBuildings or {}
                mem.alarmBuildings[key] = getGameTime():getWorldAgeHours()
                mem.blockedBuildings[key] = mem.blockedBuildings[key] or ("alarm " .. PZBridge.gameTimeStr())
                PZBridge.saveMemFile()
                -- Бежать только когда действует агент (играет человек - его дело), и только если
                -- сигнализация близко (до 20 клеток) или персонаж на улице. Далеко и в доме
                -- безопаснее сидеть тихо: зомби идут к сигнализации мимо, а улица ведёт в толпу.
                local agentActive = S.job ~= nil or now - (S.lastAgentCmdMs or 0) <= 120000
                local psq = player:getCurrentSquare()
                local inside = psq and psq:getBuilding() ~= nil and U.try(psq:getBuilding(), "getDef") ~= def
                local flee = agentActive and (d <= 20 or not inside)
                PZBridge.event("alarm", { building = key, x = math.floor(cx), y = math.floor(cy), dist = U.round(d, 1), fleeing = flee, inside = inside == true },
                    flee and "house alarm went off: zombies from the whole area will come; leaving"
                         or "house alarm went off " .. math.floor(d) .. " tiles away: staying inside and quiet, zombies go to the alarm")
                if not agentActive then
                    -- играет человек: только отметить здание
                elseif flee then
                    PZBridge.notify(T("UI_PZBridge_Alarm"), true)
                    if S.job then PZBridge.stopJob("alarm", "interrupted") end
                    if isGamePaused() then PZBridge.setPause(false) end
                    L.startFlee({ id = nil, tool = "flee" }, player, { distance = 60, mode = "run", x = cx, y = cy })
                else
                    PZBridge.notify(T("UI_PZBridge_AlarmStay"), true)
                end
            end
        end
    end
end

-- Открытая дверь или целое открытое окно рядом с игроком (то, через что он только что вошёл).
function L.openingBehind(player)
    local best, bestD
    local px, py = player:getX(), player:getY()
    P.eachSquare(px, py, player:getZ(), 1, function(sq)
        local objs = sq:getObjects()
        for i = 0, objs:size() - 1 do
            local o = objs:get(i)
            local ok = (P.isDoor(o) or (P.isWindow(o) and not U.try(o, "isSmashed"))) and U.try(o, "IsOpen") == true
            if ok then
                local d = U.dist(sq:getX() + 0.5, sq:getY() + 0.5, px, py)
                if d <= 1.8 and (not bestD or d < bestD) then best, bestD = o, d end
            end
        end
    end)
    return best
end

-- Закрыть дверь или окно (ванильным действием).
function L.queueClose(player, o)
    if P.isDoor(o) then
        ISTimedActionQueue.add(ISOpenCloseDoor:new(player, o))
    else
        ISTimedActionQueue.add(ISOpenCloseWindow:new(player, o))
    end
end

-- Здание, куда не пройти (путь упёрся в запертую дверь). Цели внутри него
-- пропускаются, пока игрок снаружи; запись снимается, когда игрок оказался внутри.
function L.buildingOfSquare(sq)
    local b = sq and sq:getBuilding()
    if not b then return nil end
    return (P.buildingKey(b))
end

function L.markBlockedBuilding(bkey, why)
    if not bkey then return end
    local mem = PZBridge.mem()
    if not mem.blockedBuildings[bkey] then
        mem.blockedBuildings[bkey] = PZBridge.gameTimeStr()
        PZBridge.saveMemFile()
        PZBridge.event("building_blocked", { building = bkey, reason = why }, "cannot get into building " .. tostring(bkey) .. ": " .. tostring(why))
    end
end

L.ALARM_HOURS = 12

-- Снять отметку «сигнализация», если прошло достаточно игровых часов.
function L.expireAlarm(bkey)
    local mem = PZBridge.mem()
    local t = mem.alarmBuildings and mem.alarmBuildings[bkey]
    if type(t) == "number" and getGameTime():getWorldAgeHours() - t >= L.ALARM_HOURS then
        mem.alarmBuildings[bkey] = nil
        mem.blockedBuildings[bkey] = nil
        PZBridge.saveMemFile()
        PZBridge.event("alarm_cooled", { building = bkey }, "alarm house can be visited again (crowd should have dispersed); approach sneaking and scan first")
        return true
    end
    return false
end

function L.isBlockedFor(player, sq)
    local bkey = L.buildingOfSquare(sq)
    if not bkey then return false end
    local mem = PZBridge.mem()
    L.expireAlarm(bkey)
    if not mem.blockedBuildings[bkey] then return false end
    local mine = L.buildingOfSquare(player:getCurrentSquare())
    if mine == bkey then
        -- игрок внутри: значит, войти можно, снимаем отметку
        mem.blockedBuildings[bkey] = nil
        PZBridge.saveMemFile()
        return false
    end
    return true
end

-- Босиком и впереди (ближе к цели, в пределах клетки) лежит битое стекло?
function L.glassAhead(player, tx, ty)
    if not P.barefoot(player) then return false end
    local px, py = player:getX(), player:getY()
    local meT = U.dist(px, py, tx + 0.5, ty + 0.5)
    local found = false
    P.eachSquare(px, py, player:getZ(), 1, function(sq)
        local cx, cy = sq:getX() + 0.5, sq:getY() + 0.5
        if U.dist(cx, cy, px, py) <= 1.5 and U.dist(cx, cy, tx + 0.5, ty + 0.5) < meT and P.hasGlass(sq) then
            found = true
            return "break"
        end
    end)
    return found
end

function L.closedDoorNear(player, tx, ty)
    local best, bestD
    local px, py = player:getX(), player:getY()
    P.eachSquare(px, py, player:getZ(), 1, function(sq)
        local objs = sq:getObjects()
        for i = 0, objs:size() - 1 do
            local o = objs:get(i)
            if P.isDoor(o) and not U.try(o, "IsOpen") and not U.try(o, "isBarricaded") then
                local locked = U.try(o, "isLocked") == true or U.try(o, "isLockedByKey") == true or L.isKnownLocked(o)
                if not locked then
                    local d = U.dist(sq:getX() + 0.5, sq:getY() + 0.5, px, py)
                    -- дверь должна быть примерно в сторону цели
                    local toT = U.dist(sq:getX() + 0.5, sq:getY() + 0.5, tx + 0.5, ty + 0.5)
                    local meT = U.dist(px, py, tx + 0.5, ty + 0.5)
                    if d <= 1.6 and toT <= meT + 0.5 and (not bestD or d < bestD) then
                        best, bestD = o, d
                    end
                end
            end
        end
    end)
    return best
end

-- Низкий забор между игроком и целью: поставить ванильное перелезание.
function Mover:tryFence(player, now)
    if not self.climbFences or self.fenceClimbs >= 4 then return nil end
    local f, dir = L.fenceToward(player, self.tx, self.ty, false)
    if not f or not IsoDirections or not IsoDirections[dir] then return nil end
    ISTimedActionQueue.clear(player)
    ISTimedActionQueue.add(PZBClimbOverFence:new(player, f, IsoDirections[dir]))
    self.fenceClimbs = self.fenceClimbs + 1
    self.state = "fence"
    self.lastMoveMs = now
    local fsq = f:getSquare()
    PZBridge.event("climb_fence", { x = fsq and fsq:getX(), y = fsq and fsq:getY(), dir = dir }, "path blocked by a low fence: climbing over")
    return "moving", "climbing over a fence", T("UI_PZBridge_StepFence")
end

-- Шаг. Возвращает "moving" | "arrived" | "failed", сообщение (англ.)
-- и, для шага "moving", текст для окна (перевод) или nil.
function Mover:update(player, now, threat)
    if self.state == "init" then
        local ok, err = self:begin(player)
        if not ok then return "failed", err end
    end
    self:applyMode(player, threat)
    -- прогресс
    local lp = self.lastPos
    if lp and U.dist(lp[1], lp[2], player:getX(), player:getY()) > 0.3 then
        self.lastPos = { player:getX(), player:getY() }
        self.lastMoveMs = now
    end
    -- босиком по битому стеклу не идём: глубокая рана на ноге
    if not self.allowGlass and L.glassAhead(player, self.tx, self.ty) then
        self:cancel(player)
        S.moveMode = nil
        return "failed", "broken glass ahead and no shoes: put shoes on or clear the glass (pickup_glass)"
    end
    -- дошли до промежуточной точки: следующий отрезок
    if self.waypoint and self.destSq and self:distLeft(player) <= 1.5 then
        local ok, err = self:begin(player)
        if not ok then return "failed", err end
        return "moving", "next leg", nil
    end
    -- лезем через окно: ждём конца действий, потом продолжаем путь
    if self.state == "window" then
        if P.isBusy(player) then return "moving", "entering through a window", T("UI_PZBridge_StepClimb") end
        local w = self.window
        local inB = self.targetB and player:getCurrentSquare() and player:getCurrentSquare():getBuilding() == self.targetB
        if inB then
            self.state = "moving"
            self.window = nil
            local ok, err = self:begin(player)
            if not ok then return "failed", err end
            return "moving"
        end
        -- окно открыто (или разбито и без стекла), а мы снаружи: лезть именно в него
        local passable = w and (U.try(w, "IsOpen") or (U.try(w, "isSmashed") and U.try(w, "isGlassRemoved")))
        if passable and (self.climbTries or 0) < 3 then
            self.climbTries = (self.climbTries or 0) + 1
            if luautils.walkAdjWindowOrDoor(player, w:getSquare(), w) then
                ISTimedActionQueue.add(ISClimbThroughWindow:new(player, w, 0))
                return "moving", "climbing through the window", T("UI_PZBridge_StepClimb")
            end
        end
        -- не открылось: пробуем ещё (окна заедают), пока не заклинит насовсем
        if w and not U.try(w, "IsOpen") and not U.try(w, "isSmashed") and U.try(w, "isPermaLocked") ~= true
            and (self.windowTries or 0) < 8 then
            self.windowTries = (self.windowTries or 0) + 1
            L.queueWindowEntry(player, w)
            return "moving", "window stuck, trying again", T("UI_PZBridge_StepClimb")
        end
        if w and U.try(w, "isPermaLocked") == true then L.markLocked(w) end
        self.triedWindows = self.triedWindows or {}
        if w then self.triedWindows[w] = true end
        if not self:tryWindow(player) then
            S.moveMode = nil
            return "failed", "cannot get into the building: doors locked, windows jammed or barricaded"
        end
        return "moving", "trying another window", T("UI_PZBridge_StepClimb")
    end
    -- перелезаем через забор: ждём конца, потом путь заново с новой стороны
    if self.state == "fence" then
        if P.isBusy(player) then return "moving", "climbing over a fence", T("UI_PZBridge_StepFence") end
        self.state = "moving"
        if self:arrived(player) then S.moveMode = nil; return "arrived" end
        local ok, err = self:begin(player)
        if not ok then return "failed", err end
        return "moving"
    end
    -- закрываем за собой: ждём конца действия и продолжаем путь
    if self.closing then
        if P.isBusy(player) then return "moving", "closing behind", T("UI_PZBridge_StepCloseBehind") end
        self.closing = false
        if self:arrived(player) then S.moveMode = nil; return "arrived" end
        local ok, err = self:begin(player)
        if not ok then return "failed", err end
        return "moving"
    end
    if self.closeBehind then
        local csq = player:getCurrentSquare()
        if csq then
            local inside = csq:getBuilding() ~= nil
            if self.wasOutside and inside then
                local opening = L.openingBehind(player)
                if opening and #P.zombies(player, self.closeRadius, false) > 0 then
                    ISTimedActionQueue.clear(player)
                    L.queueClose(player, opening)
                    self.closing = true
                    self.lastMoveMs = now
                    local osq = opening:getSquare()
                    PZBridge.event("closed_behind", { x = osq:getX(), y = osq:getY(), z = osq:getZ(), kind = P.isDoor(opening) and "door" or "window" },
                        "entered a building with zombies nearby: closing it behind")
                    self.wasOutside = false
                    return "moving", "closing behind", T("UI_PZBridge_StepCloseBehind")
                end
            end
            self.wasOutside = not inside
        end
    end
    if self:arrived(player) then
        S.moveMode = nil
        return "arrived"
    end
    local busy = P.isBusy(player)
    -- упёрлись в запертую дверь (2 с без движения): не дёргать её, путь закрыт
    if (now - self.lastMoveMs) > 2000 then
        local ld = L.lockedDoorAhead(player, self.tx, self.ty)
        if ld then
            L.markLocked(ld)
            self:cancel(player)
            if self:tryWindow(player) then
                return "moving", "door locked, going through a window", T("UI_PZBridge_StepClimb")
            end
            S.moveMode = nil
            local lsq = ld:getSquare()
            return "failed", "path blocked by a locked door at " .. lsq:getX() .. "," .. lsq:getY()
        end
        -- стоим у низкого забора, а цель за ним: перелезть (ванильное действие игрока)
        local fst, fmsg, fui = self:tryFence(player, now)
        if fst then return fst, fmsg, fui end
    end
    local stuck = (now - self.lastMoveMs) > 6000
    if (not busy) or stuck then
        if self.openDoors and self.doorsOpened < 6 then
            -- прошлая попытка открыть дверь: если она так и не открылась, дверь заперта, больше не пробуем
            if self.lastDoor and not busy then
                if not U.try(self.lastDoor, "IsOpen") then L.markLocked(self.lastDoor) end
                self.lastDoor = nil
            end
            local door = L.closedDoorNear(player, self.tx, self.ty)
            if door then
                ISTimedActionQueue.clear(player)
                ISTimedActionQueue.add(ISOpenCloseDoor:new(player, door))
                self.doorsOpened = self.doorsOpened + 1
                self.state = "door"
                self.lastDoor = door
                self.lastMoveMs = now
                return "moving", "opening door", T("UI_PZBridge_StepOpenDoor")
            end
        end
        if self.state == "door" and busy then return "moving" end
        -- путь не нашёлся или кончился у забора: перелезть, прежде чем искать путь заново
        if not busy then
            local fst, fmsg, fui = self:tryFence(player, now)
            if fst then return fst, fmsg, fui end
        end
        if self.lastDoor and not busy then
            if not U.try(self.lastDoor, "IsOpen") then L.markLocked(self.lastDoor) end
            self.lastDoor = nil
        end
        self.repaths = self.repaths + 1
        if self.repaths > self.maxRepaths then
            S.moveMode = nil
            return "failed", "cannot reach (no path or stuck)"
        end
        local ok, err = self:begin(player)
        if not ok then return "failed", err end
    end
    return "moving"
end

function Mover:cancel(player)
    S.moveMode = nil
    if player then
        pcall(ISTimedActionQueue.clear, player)
    end
end

---------------------------------------------------------------------------
-- move_to
---------------------------------------------------------------------------

function L.startMoveTo(ctx, p, x, y, z, args)
    args = args or {}
    local g = L.mergeGuard(args)
    local useGuard = args.guard ~= false
    local mover = L.newMover(x, y, z or p:getZ(), { mode = args.mode or "auto", adjacent = args.adjacent, arrive = args.arrive, open_doors = args.open_doors, allow_glass = args.allow_glass,
        close_behind = args.close_behind, close_radius = args.close_radius, climb_fences = args.climb_fences })
    local timeout = (args.timeout or 300) * 1000
    local job = { name = ctx.tool or "move_to", step = "going to " .. math.floor(x) .. "," .. math.floor(y),
                  stepUI = T("UI_PZBridge_StepGoTo", math.floor(x), math.floor(y)) }
    -- без предохранителя или бегом агент уже решил идти мимо зомби (уход от погони):
    -- автопауза такой ход не останавливает
    job.noAutopause = (not useGuard) or args.mode == "run" or args.mode == "sprint"
    job.update = function(job, player, now)
        local threat = P.threat(player, g)
        job.threat = threat
        if useGuard and threat.danger then
            mover:cancel(player)
            local reason = threat.seeing > 0 and "a zombie sees me" or ("zombie at " .. tostring(threat.nearest_dist) .. " tiles")
            PZBridge.event("guard", { reason = reason, nearest = threat.nearest and P.strip({ threat.nearest })[1] or nil }, reason)
            if args.flee_on_threat then
                L.startFlee({ id = job.cmdId, tool = "flee" }, player, { distance = g.flee_distance, mode = "run" })
                return nil
            end
            return "interrupted", "threat: " .. reason, { threat = reason, x = U.round(player:getX(), 1), y = U.round(player:getY(), 1) }
        end
        if now - job.startedMs > timeout then
            mover:cancel(player)
            return "failed", "move timeout"
        end
        local st, msg, msgUI = mover:update(player, now, threat)
        job.step = (msg or ("going to " .. mover.tx .. "," .. mover.ty)) .. " [" .. tostring(mover.current) .. "]"
        job.stepUI = (msgUI or T("UI_PZBridge_StepGoTo", mover.tx, mover.ty)) .. " [" .. L.modeName(mover.current) .. "]"
        if st == "arrived" then
            return "done", "arrived", { x = U.round(player:getX(), 1), y = U.round(player:getY(), 1), z = math.floor(player:getZ()) }
        elseif st == "failed" then
            return "failed", msg
        end
        return nil
    end
    job.stop = function(job, player) mover:cancel(player) end
    PZBridge.startJob(job, ctx)
    return "running", "moving"
end

---------------------------------------------------------------------------
-- flee: убежать от зомби (ближайшего или от точки) на distance клеток.
---------------------------------------------------------------------------

function L.fleePoint(player, fx, fy, dist)
    local px, py, pz = player:getX(), player:getY(), player:getZ()
    local ax, ay = px - fx, py - fy
    local len = math.sqrt(ax * ax + ay * ay)
    if len < 0.01 then ax, ay, len = 1, 0, 1 end
    ax, ay = ax / len, ay / len
    local base = math.atan2 and math.atan2(ay, ax) or math.atan(ay, ax)
    local offsets = { 0, 0.5, -0.5, 1.0, -1.0, 1.5, -1.5, 2.0, -2.0 }
    -- Не убегать в другую толпу: у каждой точки считаем зомби рядом с ней и у середины пути,
    -- берём точку с наименьшим числом (при равенстве - ближе к направлению «от угрозы»).
    local all = P.zombies(player, 60, false)
    local function crowdAt(x, y, r)
        local n = 0
        for _, z in ipairs(all) do
            if U.dist(z.x, z.y, x, y) <= r then n = n + 1 end
        end
        return n
    end
    local best, bestScore
    for si, scale in ipairs({ 1.0, 0.7, 0.45 }) do
        for oi, off in ipairs(offsets) do
            local a = base + off
            local tx = px + math.cos(a) * dist * scale
            local ty = py + math.sin(a) * dist * scale
            local sq = P.square(tx, ty, pz)
            if sq and U.try(sq, "isFree", false) and U.try(sq, "isSolidFloor") ~= false then
                local mx, my = (px + tx) / 2, (py + ty) / 2
                local score = crowdAt(tx, ty, 15) * 10 + crowdAt(mx, my, 8) * 10 + oi + si * 3
                if not bestScore or score < bestScore then best, bestScore = sq, score end
            end
        end
    end
    return best
end

function L.startFlee(ctx, p, args)
    args = args or {}
    local dist = args.distance or PZBridge.guard.flee_distance or 15
    local mode = args.mode or "run"
    local fx, fy
    if args.x and args.y then
        fx, fy = args.x, args.y
    else
        local zs = P.zombies(p, 30, false)
        if not zs[1] then return "ok", "no zombies to flee from" end
        -- центр масс ближних зомби
        local sx, sy, n = 0, 0, 0
        for _, z in ipairs(zs) do
            if z.dist <= 12 or n == 0 then sx = sx + z.x; sy = sy + z.y; n = n + 1 end
        end
        fx, fy = sx / n, sy / n
    end
    local sq = L.fleePoint(p, fx, fy, dist)
    if not sq then return "error", "no free square to retreat to" end
    local mover = L.newMover(sq:getX(), sq:getY(), sq:getZ(), { mode = mode, arrive = 1.5 })
    local job = { name = "flee", step = "fleeing", stepUI = T("UI_PZBridge_StepFlee") }
    job.update = function(job, player, now)
        local st, msg = mover:update(player, now, nil)
        local dNow = U.dist(player:getX(), player:getY(), fx, fy)
        job.step = "fleeing, distance to threat " .. U.round(dNow, 1)
        job.stepUI = T("UI_PZBridge_StepFleeDist", U.round(dNow, 1))
        if st == "arrived" or dNow >= dist then
            mover:cancel(player)
            return "done", "retreated", { x = U.round(player:getX(), 1), y = U.round(player:getY(), 1), dist_from_threat = U.round(dNow, 1) }
        elseif st == "failed" then
            return "failed", msg
        end
        if now - job.startedMs > 60000 then return "failed", "flee timeout" end
        return nil
    end
    job.stop = function(job, player) mover:cancel(player) end
    PZBridge.startJob(job, ctx)
    return "running", "fleeing"
end

---------------------------------------------------------------------------
-- search: обход контейнеров с фильтром.
---------------------------------------------------------------------------

-- Собрать контейнеры по области.
local function containerEntry(c, o)
    if not c or not o then return nil end
    local sq = U.try(o, "getSquare")
    if not sq then return nil end
    local oi = U.try(o, "getObjectIndex") or 0
    local ci = 0
    local cc = U.try(o, "getContainerCount") or 1
    for i = 0, cc - 1 do
        if o:getContainerByIndex(i) == c then ci = i end
    end
    return { c = c, o = o, sq = sq, cid = P.containerId(sq, oi, ci) }
end

function L.collectContainers(player, scope, target, radius, includeCorpses)
    local list = {}
    local seen = {}
    local function add(e)
        if e and not seen[e.cid] then
            if (not includeCorpses) and instanceof(e.o, "IsoDeadBody") then return end
            if U.try(e.c, "getType") == "floor" then return end
            seen[e.cid] = true
            list[#list + 1] = e
        end
    end
    local function addSquare(sq)
        local objs = sq:getObjects()
        for i = 0, objs:size() - 1 do
            local o = objs:get(i)
            local cc = U.try(o, "getContainerCount") or 0
            for ci = 0, cc - 1 do
                local c = o:getContainerByIndex(ci)
                if c then add({ c = c, o = o, sq = sq, cid = P.containerId(sq, i, ci) }) end
            end
        end
        -- трупы лежат не среди объектов клетки, а в списке «статичных движущихся»
        if includeCorpses then
            local sm = U.try(sq, "getStaticMovingObjects")
            if sm then
                for k = 0, sm:size() - 1 do
                    local body = sm:get(k)
                    if instanceof(body, "IsoDeadBody") then
                        local c = U.try(body, "getContainer")
                        if c then add({ c = c, o = body, sq = sq, cid = P.corpseId(sq, k) }) end
                    end
                end
            end
        end
    end
    local function addRoom(room)
        local cl = U.try(room, "getContainer")
        if cl then
            for i = 0, cl:size() - 1 do
                local c = cl:get(i)
                add(containerEntry(c, U.try(c, "getParent")))
            end
        end
        local sqs = U.try(room, "getSquares")
        if sqs then
            for i = 0, sqs:size() - 1 do addSquare(sqs:get(i)) end
        end
    end
    local building = nil
    if scope == "container" then
        local c, o, sq = P.resolveContainer(target)
        if c then add({ c = c, o = o, sq = sq, cid = target }) end
        return list, nil
    elseif scope == "room" then
        local sq = player:getCurrentSquare()
        local room = sq and sq:getRoom()
        if not room then return list, "player is not in a room" end
        addRoom(room)
        return list, nil
    elseif scope == "building" then
        if target then
            -- здание может быть на другом уровне (подвал, бункер, второй этаж)
            local pz = math.floor(player:getZ())
            for _, z in ipairs({ pz, pz - 1, pz + 1, pz - 2 }) do
                P.eachSquare(player:getX(), player:getY(), z, 30, function(sq)
                    local b = sq:getBuilding()
                    if b and P.buildingKey(b) == tostring(target) then building = b; return "break" end
                end)
                if building then break end
            end
            if not building then return list, "building " .. tostring(target) .. " not found nearby" end
        else
            building = player:getCurrentBuilding()
            if not building then
                -- ближайшее непосещённое здание
                local mem = PZBridge.mem()
                local best, bestD
                P.eachSquare(player:getX(), player:getY(), player:getZ(), 30, function(sq)
                    local b = sq:getBuilding()
                    if b then
                        local key = P.buildingKey(b)
                        if key and not mem.visitedBuildings[key] then
                            local d = U.dist(sq:getX(), sq:getY(), player:getX(), player:getY())
                            if not bestD or d < bestD then best, bestD = b, d end
                        end
                    end
                end)
                building = best
            end
            if not building then return list, "no unvisited buildings nearby" end
        end
        local _, def = P.buildingKey(building)
        local rooms = def and U.try(def, "getRooms")
        if rooms then
            for i = 0, rooms:size() - 1 do
                local rd = rooms:get(i)
                local room = U.try(rd, "getIsoRoom")
                if room then addRoom(room) end
            end
        end
        return list, nil, building
    else
        P.eachSquare(player:getX(), player:getY(), player:getZ(), U.clamp(radius or 8, 1, 20), addSquare)
        return list, nil
    end
end

-- Открыть контейнер так же, как это делает окно лута (заполнить при первом осмотре).
function L.exploreContainer(c, player)
    if not U.try(c, "isExplored") then
        if ItemPicker and ItemPicker.fillContainer then
            pcall(ItemPicker.fillContainer, c, player)
        end
        pcall(c.setExplored, c, true)
    end
end

function L.rememberContainer(cid, c)
    local mem = PZBridge.mem()
    mem.visitedContainers[cid] = true
    local items = {}
    for i, it in ipairs(P.containerItems(c)) do
        if i > 40 then break end
        local inf = P.itemInfo(it, false)
        items[#items + 1] = { id = inf.id, fullType = inf.fullType, name = inf.name, cat = inf.cat,
                              rotten = inf.rotten, poison = inf.poison, fluid = inf.fluid }
    end
    mem.knownContainers[cid] = { t = PZBridge.gameTimeStr(), type = U.try(c, "getType"), items = items }
    -- ограничить размер памяти
    local n = 0
    for _ in pairs(mem.knownContainers) do n = n + 1 end
    if n > 400 then
        for k, _ in pairs(mem.knownContainers) do
            mem.knownContainers[k] = nil
            n = n - 1
            if n <= 350 then break end
        end
    end
end

function L.startSearch(ctx, p, args)
    args = args or {}
    local scope = args.scope or "building"
    local filter = args.filter
    local stopOnFirst = args.stop_on_first ~= false and filter ~= nil
    if args.stop_on_first == false then stopOnFirst = false end
    local includeVisited = args.include_visited == true
    local g = L.mergeGuard(args)
    local useGuard = args.guard ~= false
    local list, err, building = L.collectContainers(p, scope, args.target, args.radius, args.include_corpses)
    if err then return "error", err end
    local mem = PZBridge.mem()
    local todo = {}
    for _, e in ipairs(list) do
        if includeVisited or not mem.visitedContainers[e.cid] then todo[#todo + 1] = e end
    end
    local bkey = building and P.buildingKey(building) or nil
    -- обыск здания закончен: крест на карте мира в центре здания (как игрок карандашом)
    local function markSearched(player, res)
        if not bkey or args.map_mark == false or not PZBridge.mapMarkBuilding then return end
        local ok, st, msg, info = pcall(PZBridge.mapMarkBuilding, player, bkey, { auto = true })
        if not res then return end
        if ok and st == "ok" then res.map_mark = info
        elseif ok then res.map_mark_skipped = msg end
    end
    if #todo == 0 then
        if bkey then mem.visitedBuildings[bkey] = true end
        local res = { searched = 0, found = U.array({}), building = bkey }
        markSearched(p, res)
        return "ok", "nothing to search (everything already visited)", res
    end
    local maxC = args.max_containers or 60
    local job = { name = "search", step = "searching", stepUI = T("UI_PZBridge_StepSearch"), result = { searched = 0, found = U.array({}), containers = U.array({}), building = bkey } }
    job.update = function(job, player, now)
        local threat = P.threat(player, g)
        if useGuard and threat.danger then
            if job.mover then job.mover:cancel(player) end
            local reason = threat.seeing > 0 and "a zombie sees me" or ("zombie at " .. tostring(threat.nearest_dist) .. " tiles")
            PZBridge.event("guard", { reason = reason }, reason)
            return "interrupted", "threat: " .. reason
        end
        if job.phase == "back_in" then
            local st = job.mover:update(player, now, threat)
            job.step = "back inside"
            if st == "moving" then return nil end
            job.mover:cancel(player)
            job.phase = nil
            -- остальные контейнеры той же части здания, куда ведёт улица, тоже пропустить:
            -- оставить только те, что ближе к персонажу, чем 12 клеток, на его этаже
            local keep = {}
            for _, t in ipairs(todo) do
                local d = U.dist(t.sq:getX() + 0.5, t.sq:getY() + 0.5, player:getX(), player:getY())
                if d <= 12 and t.sq:getZ() == player:getZ() then keep[#keep + 1] = t
                else job.result.containers[#job.result.containers + 1] = { id = t.cid, skipped = "other part of the building, outside route" } end
            end
            todo = keep
            return nil
        end
        if job.cur == nil then
            if #todo == 0 or job.result.searched >= maxC then
                -- здание обыскано, только если ни один контейнер не пропущен (заперто, не дойти)
                local skipped = 0
                for _, c in ipairs(job.result.containers) do if c.skipped then skipped = skipped + 1 end end
                if skipped > 0 then job.result.skipped = skipped end
                if bkey and #todo == 0 and not job.outsideSkips and skipped == 0 then
                    mem.visitedBuildings[bkey] = true
                    markSearched(player, job.result)
                end
                local n = #job.result.found
                return "done", (n > 0) and ("found: " .. n) or "nothing matching", job.result
            end
            -- ближайший следующий
            local bi, bd
            for i, e in ipairs(todo) do
                local d = U.dist(e.sq:getX() + 0.5, e.sq:getY() + 0.5, player:getX(), player:getY()) + math.abs(e.sq:getZ() - player:getZ()) * 8
                if not bd or d < bd then bi, bd = i, d end
            end
            job.cur = table.remove(todo, bi)
            job.mover = L.newMover(job.cur.sq:getX(), job.cur.sq:getY(), job.cur.sq:getZ(), { mode = args.mode or "auto", adjacent = true, max_repaths = 3, climb_fences = args.climb_fences })
            job.phase = "walk"
        end
        local e = job.cur
        if job.phase == "walk" then
            -- Контейнер внутри здания, а путь к нему ведёт на улицу (другая часть здания за
            -- запертой дверью): на улице видно издалека. Если вокруг есть зомби, не выходить:
            -- пропустить контейнер и вернуться внутрь.
            local psq = player:getCurrentSquare()
            local pOut = psq and U.try(psq, "isOutside") == true
            -- «внутри» считаем только само обыскиваемое здание: путь к нему из другого дома
            -- по улице - обычная дорога, а не обход
            local pb = psq and psq:getBuilding()
            if psq and not pOut and pb and bkey and P.buildingKey(pb) == bkey then
                job.lastInside = { psq:getX(), psq:getY(), psq:getZ() }
            end
            if pOut and job.lastInside and args.outside ~= true and U.try(e.sq, "isOutside") ~= true then
                local zs = P.zombies(player, args.outside_radius or 25, false)
                if #zs > 0 then
                    job.mover:cancel(player)
                    job.result.containers[#job.result.containers + 1] = { id = e.cid, skipped = "route goes outside with zombies near (" .. #zs .. " within 25)" }
                    job.outsideSkips = (job.outsideSkips or 0) + 1
                    if job.outsideSkips == 1 then
                        PZBridge.event("search_outside_skip", { zombies = #zs }, "the way to the rest of the building goes outside and zombies are near: skipping it")
                    end
                    job.cur = nil
                    local li = job.lastInside
                    job.mover = L.newMover(li[1], li[2], li[3], { mode = "sneak", arrive = 0.8 })
                    job.phase = "back_in"
                    return nil
                end
            end
            local st, msg = job.mover:update(player, now, threat)
            local ctype = tostring(U.try(e.c, "getType"))
            job.step = "going to " .. ctype .. " (" .. e.sq:getX() .. "," .. e.sq:getY() .. ")"
            job.stepUI = T("UI_PZBridge_StepSearchGo", ctype, e.sq:getX(), e.sq:getY())
            if st == "arrived" then
                job.mover:cancel(player)
                job.phase = "look"
                job.lookUntil = now + 500
                pcall(player.faceThisObject, player, e.o)
            elseif st == "failed" then
                job.result.containers[#job.result.containers + 1] = { id = e.cid, skipped = msg }
                job.cur = nil
            end
            return nil
        end
        if job.phase == "look" then
            if now < job.lookUntil then return nil end
            L.exploreContainer(e.c, player)
            L.rememberContainer(e.cid, e.c)
            job.result.searched = job.result.searched + 1
            local matched = U.array({})
            local summary = { id = e.cid, type = U.try(e.c, "getType"), count = e.c:getItems():size() }
            -- комната контейнера (kitchen, bedroom...), если объект в комнате
            local osq = e.sq or (e.o and U.try(e.o, "getSquare"))
            local oroom = osq and U.try(osq, "getRoom")
            if oroom then summary.room = U.try(oroom, "getName") end
            for _, it in ipairs(P.containerItems(e.c)) do
                if filter == nil or P.matches(it, filter) then
                    local inf = P.itemInfo(it, true)
                    inf.where = e.cid
                    matched[#matched + 1] = inf
                end
            end
            if filter then summary.matched = #matched else summary.items = matched end
            job.result.containers[#job.result.containers + 1] = summary
            PZBridge.event("container_searched", summary)
            job.cur = nil
            if filter and #matched > 0 then
                for _, inf in ipairs(matched) do
                    job.result.found[#job.result.found + 1] = inf
                    PZBridge.event("found", { item = inf, container = e.cid }, "found: " .. tostring(inf.name))
                end
                if args.take then
                    local it = U.try(e.c, "getItemWithID", matched[1].id)
                    if it then
                        ISTimedActionQueue.add(ISInventoryTransferUtil.newInventoryTransferAction(player, it, e.c, player:getInventory()))
                        job.result.taken = matched[1]
                    end
                end
                if stopOnFirst then
                    job.phase = "finish"
                    return nil
                end
            end
            return nil
        end
        if job.phase == "finish" then
            if P.isBusy(player) then return nil end
            return "done", "found: " .. tostring(job.result.found[1] and job.result.found[1].name), job.result
        end
        return nil
    end
    job.stop = function(job, player)
        if job.mover then job.mover:cancel(player) end
        if job.stepTo then ISTimedActionQueue.clear(player); job.stepTo = nil end
    end
    PZBridge.startJob(job, ctx)
    return "running", "searching " .. #todo .. " containers"
end

---------------------------------------------------------------------------
-- fight: цикл ближнего боя.
--   until = "clear" | "kills:N" | "target:ID"
---------------------------------------------------------------------------

function L.bestWeapon(player, firearms)
    local best, bestS
    for _, it in ipairs(P.inventoryItems(player)) do
        if instanceof(it, "HandWeapon") and (firearms or not U.try(it, "isRanged")) then
            local s = P.weaponScore(it)
            if s > 0.1 and (not bestS or s > bestS) then best, bestS = it, s end
        end
    end
    return best, bestS
end

function L.weaponRange(player)
    local w = player:getPrimaryHandItem()
    local r = 0.9
    if w and instanceof(w, "HandWeapon") then
        r = U.try(w, "getMaxRange", player) or U.try(w, "getMaxRange") or 0.9
    end
    return math.max(0.8, r + 0.15)
end

-- Один удар по зомби ванильным механизмом атаки игрока.
-- IsoLivingCharacter.AttemptAttack(float) вызывает Lua-хук "Attack"
-- (ISReloadWeaponAction.attackHook), который и делает DoAttack.
function L.attack(player, z)
    pcall(player.faceThisObject, player, z)
    if U.try(player, "isAttackStarted") or U.try(player, "isPerformingAttackAnimation") then return false end
    pcall(player.setDoShove, player, false)
    pcall(player.setIsAiming, player, true)
    -- по лежачему зомби бить в пол (добивание)
    local onFloor = U.try(z, "isOnFloor") == true
    pcall(player.setAimAtFloor, player, onFloor)
    local w = player:getPrimaryHandItem()
    if w and instanceof(w, "HandWeapon") and U.try(w, "isRanged") then
        -- без пересчёта баллистики огнестрел падает с NPE
        pcall(player.updateBallistics, player)
    end
    local ok = pcall(player.AttemptAttack, player, 0.0)
    if not ok then
        ok = pcall(player.DoAttack, player, 0.0)
    end
    return ok
end

-- Точка у головы лежачего зомби: игра сама считает клетку головы по кости
-- Bip01_Head (IsoZombie:getHeadSquare). Берём направление от центра тела к этой
-- клетке и ставим точку на ~0.65 клетки от центра тела. Если клетка головы
-- совпадает с клеткой тела или недоступна, остаётся центр тела.
function L.headPoint(z, player, offset)
    local zx, zy, zz = z:getX(), z:getY(), z:getZ()
    -- направление от центра тела к голове: лицом вниз голова впереди, на спине - сзади
    local dirx, diry
    local fx, fy = U.try(z, "getForwardDirectionX"), U.try(z, "getForwardDirectionY")
    if fx and fy then
        local sgn = (U.try(z, "isFallOnFront") == true) and 1 or -1
        dirx, diry = fx * sgn, fy * sgn
    end
    -- Клетка головы от игры (по кости головы) - главный источник, направление
    -- взгляда только уточняет угол. Если зомби упал вбок, взгляд может не совпасть
    -- с телом: тогда (расхождение больше 50 градусов) берём направление на клетку головы.
    L.lastHeadSrc = dirx and "facing" or "none"
    local hs = U.try(z, "getHeadSquare", player)
    if hs then
        local hx, hy = hs:getX() + 0.5 - zx, hs:getY() + 0.5 - zy
        local d = math.sqrt(hx * hx + hy * hy)
        if d > 0.3 then
            local ux, uy = hx / d, hy / d
            local agree = false
            if dirx then
                local n = math.sqrt(dirx * dirx + diry * diry)
                if n > 0.01 then agree = ((dirx * ux + diry * uy) / n) > 0.64 end
            end
            if agree then
                L.lastHeadSrc = "facing+square"
            else
                dirx, diry = ux, uy
                L.lastHeadSrc = "square"
            end
        end
    end
    if dirx then
        local n = math.sqrt(dirx * dirx + diry * diry)
        if n > 0.01 then
            local off = offset or L.headOffset or 0.85
            return zx + dirx / n * off, zy + diry / n * off, zz, true
        end
    end
    return zx, zy, zz, false
end

-- Куда встать у лежачего зомби. Сначала на грудь (лицом к голове), но эта точка
-- бывает в непроходимой клетке (рама окна, стена, мебель): тогда на центр тела,
-- потом рядом с телом со своей стороны. tries - сколько раз уже не дошли.
function L.standPoint(player, zo, tries, offset)
    local zx, zy, zz = zo:getX(), zo:getY(), zo:getZ()
    local cands = {}
    local hx, hy = L.headPoint(zo, player, offset)
    cands[#cands + 1] = { hx, hy }
    cands[#cands + 1] = { zx, zy }
    local px, py = player:getX(), player:getY()
    local d = math.max(0.01, U.dist(px, py, zx, zy))
    cands[#cands + 1] = { zx + (px - zx) / d * 0.55, zy + (py - zy) / d * 0.55 }
    local function free(x, y)
        local sq = getCell():getGridSquare(math.floor(x), math.floor(y), math.floor(zz))
        if not sq then return false end
        if U.try(sq, "isSolid") == true or U.try(sq, "isSolidTrans") == true then return false end
        return true
    end
    -- по две попытки на точку, непроходимые пропускаем
    local start = math.min(#cands, math.floor((tries or 0) / 2) + 1)
    for i = start, #cands do
        local c = cands[i]
        if free(c[1], c[2]) then return c[1], c[2], zz end
    end
    local c = cands[#cands]
    return c[1], c[2], zz
end

-- Удар по лежачему: развернуться к голове, затем удар ногой (shove) или оружием.
function L.finishDowned(player, z, how)
    local hx, hy = L.headPoint(z, player)
    pcall(player.faceLocationF, player, hx, hy)
    if U.try(player, "isAttackStarted") or U.try(player, "isPerformingAttackAnimation") then return false end
    pcall(player.setIsAiming, player, true)
    pcall(player.setAimAtFloor, player, true)
    pcall(player.setDoShove, player, how ~= "weapon")
    local ok = pcall(player.AttemptAttack, player, 0.0)
    if not ok then ok = pcall(player.DoAttack, player, 0.0) end
    return ok
end

-- Толчок (валит стоящего зомби) или, если зомби лежит, удар ногой (stomp):
-- тот же ванильный путь атаки, но с флагом shove.
function L.shove(player, z)
    pcall(player.faceThisObject, player, z)
    if U.try(player, "isAttackStarted") or U.try(player, "isPerformingAttackAnimation") then return false end
    pcall(player.setIsAiming, player, true)
    pcall(player.setAimAtFloor, player, U.try(z, "isOnFloor") == true)
    pcall(player.setDoShove, player, true)
    local ok = pcall(player.AttemptAttack, player, 0.0)
    if not ok then ok = pcall(player.DoAttack, player, 0.0) end
    return ok
end

-- Закрытая дверь или окно рядом с зомби, между ним и персонажем (зомби ломится в них).
function L.doorBetween(player, z)
    local zsq = z and z:getCurrentSquare()
    if not zsq then return nil end
    local cell = getCell()
    local px, py = player:getX(), player:getY()
    local zx, zy = z:getX(), z:getY()
    local dpz = U.dist(px, py, zx, zy)
    local best, bestD
    for dx = -1, 1 do
        for dy = -1, 1 do
            local sq = cell:getGridSquare(zsq:getX() + dx, zsq:getY() + dy, zsq:getZ())
            if sq then
                local objs = sq:getObjects()
                for i = 0, objs:size() - 1 do
                    local o = objs:get(i)
                    local closedWindow = P.isWindow(o) and U.try(o, "IsOpen") ~= true and U.try(o, "isSmashed") ~= true
                        and U.try(o, "isPermaLocked") ~= true
                    if (P.isDoor(o) or closedWindow) and U.try(o, "IsOpen") ~= true and U.try(o, "isBarricaded") ~= true then
                        local ox, oy = sq:getX() + 0.5, sq:getY() + 0.5
                        local dz = U.dist(ox, oy, zx, zy)
                        -- дверь ближе к персонажу, чем сам зомби: она стоит между ними
                        if dz <= 1.6 and U.dist(ox, oy, px, py) < dpz + 0.3 and (not bestD or dz < bestD) then
                            best, bestD = o, dz
                        end
                    end
                end
            end
        end
    end
    return best
end

-- Засада у двери: зомби бьётся в закрытую дверь и сам не войдёт, ждать бессмысленно.
-- Подойти к двери со своей стороны, отпереть, если заперта, открыть и сразу толкнуть
-- зомби на землю; дальше бой обычным путём (встать на грудь и добить).
-- Возвращает true, пока засада идёт (цикл боя ждёт).
function L.doorAmbush(player, job, z, now, zid)
    local a = job.amb
    local gave = job.unreachable and job.unreachable[zid or z]
    if not a and gave and now - gave < 60000 then return false end
    if not a then
        -- ждём 2.5 с: если зомби стоит на месте, а между нами закрытая дверь, он не войдёт
        local zx, zy = z:getX(), z:getY()
        local w = job.waitAt
        if not w or w.id ~= z or U.dist(w.x, w.y, zx, zy) > 0.5 then
            job.waitAt = { id = z, x = zx, y = zy, t = now }
            return false
        end
        if now - w.t < 2500 then return false end
        local door = L.doorBetween(player, z)
        if not door then return false end
        a = { door = door, phase = "approach", t = now, window = P.isWindow(door) }
        job.amb = a
        job.waitAt = nil
        PZBridge.event("door_ambush", { x = door:getSquare():getX(), y = door:getSquare():getY() }, "zombie is banging on a closed door: opening it and shoving first")
    end
    local door = a.door
    job.step = "door ambush: " .. a.phase
    job.stepUI = T("UI_PZBridge_StepDoorAmbush")
    if now - a.t > 20000 then
        -- не вышло за 20 с: бросить засаду, этого зомби пока не трогать
        job.amb = nil
        job.unreachable = job.unreachable or {}
        job.unreachable[zid or z] = now
        return false
    end
    if a.phase == "approach" then
        if P.isBusy(player) then return true end
        local dsq = door:getSquare()
        local ok = luautils.walkAdjWindowOrDoor(player, dsq, door)
        if not ok then job.amb = nil; return false end
        a.phase = "unlock"
        return true
    end
    if a.phase == "unlock" and a.window then a.phase = "open" end
    if a.phase == "unlock" then
        if P.isBusy(player) then return true end
        local locked = (U.try(door, "isLocked") == true) or (U.try(door, "isLockedByKey") == true)
        if locked and not a.unlockTried then
            a.unlockTried = true
            ISTimedActionQueue.add(ISLockDoor:new(player, door, false))
            return true
        end
        if locked then
            -- ключа нет: дверь держит зомби снаружи, в засаду не выйти
            job.amb = nil
            job.unreachable = job.unreachable or {}
            job.unreachable[zid or z] = now
            return false
        end
        a.phase = "open"
    end
    if a.phase == "open" then
        if P.isBusy(player) then return true end
        if U.try(door, "IsOpen") ~= true then
            -- лицом к зомби заранее, чтобы толчок вышел сразу после открытия
            pcall(player.faceThisObject, player, z)
            if a.window then
                ISTimedActionQueue.add(ISOpenCloseWindow:new(player, door))
            else
                ISTimedActionQueue.add(ISOpenCloseDoor:new(player, door))
            end
        end
        a.phase = "strike"
        a.openAt = now
        return true
    end
    if a.phase == "strike" then
        if U.try(door, "IsOpen") ~= true then
            -- окно открывается не с первого раза: ещё попытки, пока не заклинит
            if a.window and not P.isBusy(player) and (a.tries or 1) < 5 and U.try(door, "isPermaLocked") ~= true then
                a.tries = (a.tries or 1) + 1
                a.phase = "open"
                return true
            end
            if now - (a.openAt or now) > 3000 and not P.isBusy(player) then
                job.amb = nil
                job.unreachable = job.unreachable or {}
                job.unreachable[zid or z] = now
                return false
            end
            return true
        end
        if a.window then
            -- в окно не толкать (вытолкнет обратно): зомби полезет, упадёт внутрь, бой добьёт его лежачим
            job.amb = nil
            return false
        end
        local d = U.dist(player:getX(), player:getY(), z:getX(), z:getY())
        if d <= 1.5 and U.try(z, "isOnFloor") ~= true then
            if L.shove(player, z) then job.lastAttackMs = now end
        end
        job.amb = nil
        return false
    end
    return false
end

local function parseUntil(u)
    if u == nil or u == "clear" then return "clear", nil end
    local k, v = string.match(tostring(u), "^(%a+):(.+)$")
    if k == "kills" then return "kills", tonumber(v) or 1 end
    if k == "target" then return "target", tonumber(v) end
    return "clear", nil
end

function L.startFight(ctx, p, args)
    args = args or {}
    local radius = args.radius or 10
    local seekRadius = args.seek_radius or 35
    local untilKind, untilVal = parseUntil(args["until"])
    local firearms = args.firearms == true
    local useGuard = args.guard ~= false
    local g = L.mergeGuard(args)
    local weaponMode = args.weapon or "best"
    local startKills = p:getZombieKills()
    local job = { name = "fight", step = "fight", stepUI = T("UI_PZBridge_StepFight"), result = { kills = 0 } }
    job.lastAttackMs = 0
    job.lastReportKills = 0
    job.noTargetSince = nil

    local function kills(player) return player:getZombieKills() - startKills end

    local function pickTarget(player)
        local zs = P.zombies(player, math.max(radius, seekRadius), false)
        if untilKind == "target" then
            for _, z in ipairs(zs) do if z.id == untilVal then return z, zs end end
            -- цель убита или пропала, а другие идут на персонажа: защищаться от них,
            -- выбирая как обычно (раньше бой искал только мёртвую цель и стоял, пока его кусали)
            job.targetGone = true
        end
        -- приоритет: кто идёт ко мне, затем ближайший; недостижимых (за запертой дверью) пропускаем минуту
        local best
        local nowMs = U.nowMs()
        for _, z in ipairs(zs) do
            local un = job.unreachable and job.unreachable[z.id]
            if un and nowMs - un > 60000 then job.unreachable[z.id] = nil; un = nil end
            local blocked = z.dist > 2 and z.obj and L.isBlockedFor(player, z.obj:getCurrentSquare())
            if math.abs(z.z - player:getZ()) < 1 and (not un or z.dist <= 2) and not blocked then
                if z.targeting and z.dist <= radius then return z, zs end
                if not best then best = z end
            end
        end
        return best, zs
    end

    local function activeCount(zs)
        local n = 0
        for _, z in ipairs(zs) do
            if z.dist <= 15 and (z.targeting or z.sees_player) then n = n + 1 end
        end
        return n
    end

    job.update = function(job, player, now)
        local k = kills(player)
        job.result.kills = k
        if k > job.lastReportKills then
            job.lastReportKills = k
            local msg, msgUI
            if untilKind == "kills" then
                msg = "killed " .. k .. "/" .. untilVal
                msgUI = T("UI_PZBridge_FightKillsGoal", k, untilVal)
            else
                msg = "killed " .. k
                msgUI = T("UI_PZBridge_FightKills", k)
            end
            PZBridge.event("fight_progress", { kills = k, goal = untilVal }, msg)
            PZBridge.notify(msgUI, false)
        end
        local threat = P.threat(player, g)
        -- предохранитель
        if useGuard and job.phase ~= "retreat" then
            local reason, reasonUI = L.guardReason(player, g, threat)
            local w = player:getPrimaryHandItem()
            if not reason and weaponMode ~= "none" and (w == nil or U.try(w, "isBroken")) then
                local nw = L.bestWeapon(player, firearms)
                if not nw then reason, reasonUI = "no usable weapon", T("UI_PZBridge_GuardNoWeapon") end
            end
            if reason then
                job.phase = "retreat"
                job.reason = reason
                job.reasonUI = reasonUI or reason
                PZBridge.notify(T("UI_PZBridge_FightRetreat", job.reasonUI, k), true)
                PZBridge.event("guard", { reason = reason, kills = k }, "retreating: " .. reason)
                local fx, fy = player:getX() + 1, player:getY()
                if threat.nearest then fx, fy = threat.nearest.x, threat.nearest.y end
                local sq = L.fleePoint(player, fx, fy, g.flee_distance or 15)
                if sq then
                    job.mover = L.newMover(sq:getX(), sq:getY(), sq:getZ(), { mode = "run", arrive = 1.5 })
                else
                    return "paused", "retreating: " .. reason .. " (nowhere to run)", job.result
                end
            end
        end
        if job.phase == "retreat" then
            local st = job.mover:update(player, now, nil)
            job.step = "retreating: " .. tostring(job.reason)
            job.stepUI = T("UI_PZBridge_StepRetreat", tostring(job.reasonUI))
            if st ~= "moving" then
                job.mover:cancel(player)
                job.phase = nil
                return "paused", "retreated: " .. tostring(job.reason) .. ", killed " .. k, job.result
            end
            return nil
        end
        -- оружие
        local w = player:getPrimaryHandItem()
        -- оружие сломалось (нож мог стать рукоятью): сказать об этом
        local lw = job.lastWeapon
        if lw and lw ~= w and (U.try(lw, "isBroken") == true or (U.try(lw, "getCondition") or 1) <= 0) and not job.brokeReported then
            job.brokeReported = true
            PZBridge.event("weapon_broke", { weapon = tostring(lw:getDisplayName()) }, "weapon broke: " .. tostring(lw:getDisplayName()))
        end
        if w and w ~= lw then job.lastWeapon = w; job.brokeReported = nil end
        if weaponMode ~= "current" and weaponMode ~= "none" and not P.isBusy(player) then
            local want
            if weaponMode == "best" then
                want = L.bestWeapon(player, firearms)
            elseif tonumber(weaponMode) then
                want = P.findItemById(player, weaponMode, 0)
            end
            if want and want ~= w and (not w or P.weaponScore(w) < P.weaponScore(want) * 0.9 or U.try(w, "isBroken")) then
                local two = (U.try(want, "isTwoHandWeapon") == true) or (U.try(want, "isRequiresEquippedBothHands") == true)
                ISInventoryPaneContextMenu.equipWeapon(want, true, two, player:getPlayerNum())
                job.step = "equipping weapon: " .. tostring(want:getDisplayName())
                job.stepUI = T("UI_PZBridge_StepTakeWeapon", tostring(want:getDisplayName()))
                return nil
            end
        end
        local target, zs = pickTarget(player)
        local active = activeCount(zs)
        -- условие завершения
        local goalMet = false
        if untilKind == "kills" then goalMet = k >= untilVal
        elseif untilKind == "clear" then
            goalMet = true
            for _, z in ipairs(zs) do if z.dist <= radius then goalMet = false; break end end
        elseif untilKind == "target" then goalMet = (job.targetGone == true) end
        if goalMet and active == 0 then
            PZBridge.notify(T("UI_PZBridge_FightDone", k), true)
            return "done", "done: killed " .. k .. " zombies", job.result
        end
        if goalMet and active > 0 and not job.reportedExtra then
            job.reportedExtra = true
            local kstr = k .. (untilVal and ("/" .. untilVal) or "")
            PZBridge.notify(T("UI_PZBridge_FightExtra", kstr, active), false)
            PZBridge.event("fight_progress", { kills = k, active = active },
                "killed " .. kstr .. ", but " .. active .. " more are coming, finishing them")
        end
        if not target then
            -- кто-то вплотную (за дверью или помеченный недостижимым): всё равно защищаться
            for _, z in ipairs(zs) do
                if z.dist <= 1.6 and math.abs(z.z - player:getZ()) < 1 and z.obj then target = z; break end
            end
        end
        if not target then
            job.noTargetSince = job.noTargetSince or now
            job.step = "looking for zombies"
            job.stepUI = T("UI_PZBridge_StepSeek")
            if now - job.noTargetSince > 20000 then
                return "failed", "no reachable zombies nearby (some may be behind locked doors), killed " .. k, job.result
            end
            return nil
        end
        job.noTargetSince = nil
        local range = L.weaponRange(player)
        local interval = args.attack_interval_ms or 650
        -- Тактика ближнего боя:
        -- 1) стоящий зомби в зоне удара: бить; если рядом стоят двое и больше - валить толчком;
        -- 2) поваленный зомби рядом: встать на него (так он не поднимется) и добивать ногой или оружием,
        --    пока рядом нет стоящих.
        local standingIn, downedNear, crowd = nil, nil, 0
        for _, zi in ipairs(zs) do
            if math.abs(zi.z - player:getZ()) < 1 and zi.obj then
                local dz = zi.on_floor or zi.crawling
                if not dz then
                    if zi.dist <= 3 then crowd = crowd + 1 end
                    if zi.dist <= range and (not standingIn or zi.dist < standingIn.dist) then standingIn = zi end
                elseif zi.dist <= 2.5 and (not downedNear or zi.dist < downedNear.dist) then
                    downedNear = zi
                end
            end
        end
        if standingIn then
            if job.mover then job.mover:cancel(player); job.mover = nil end
            if job.closeStep then ISTimedActionQueue.clear(player); job.closeStep = nil; job.closeTries = 0 end
            if job.stepTo then ISTimedActionQueue.clear(player); job.stepTo = nil end
            local doShove = crowd >= 2 and args.shove ~= false
            job.step = (doShove and "shoving " or "hitting ") .. tostring(standingIn.id) .. ", standing nearby " .. crowd .. ", killed " .. k
            job.stepUI = T("UI_PZBridge_StepTarget", tostring(standingIn.id), standingIn.dist, k)
            if now - job.lastAttackMs > interval then
                local ok
                if doShove then ok = L.shove(player, standingIn.obj) else ok = L.attack(player, standingIn.obj) end
                if ok then job.lastAttackMs = now end
            end
            return nil
        end
        if downedNear then
            job.onTop = job.onTop or {}
            local tries = job.onTop[downedNear.id] or 0
            job.step = "finishing downed " .. tostring(downedNear.id) .. " at " .. tostring(downedNear.dist) .. ", killed " .. k
            job.stepUI = T("UI_PZBridge_StepTarget", tostring(downedNear.id), downedNear.dist, k)
            -- встать точно на тело: путь по точным координатам (не по центру клетки),
            -- цель пересчитывается, если тело при падении сместилось
            local zo = downedNear.obj
            -- встать на грудь (между центром тела и головой) лицом к голове:
            -- так зомби прижат, а удар ногой приходится в голову
            local zx, zy, zzz = L.standPoint(player, zo, tries, args.stand_offset or 0.35)
            local hd = U.dist(player:getX(), player:getY(), zx, zy)
            job.step = job.step .. ", to chest " .. tostring(U.round(hd, 2)) .. ", tries " .. tostring(tries) .. ", head by " .. tostring(L.lastHeadSrc)
            local onTopDist = args.on_top_dist or 0.35
            local maxTries = 8
            if hd > onTopDist and tries < maxTries and downedNear.dist > 0.55 then
                if job.mover then job.mover:cancel(player); job.mover = nil end
                local moved = job.stepTo ~= nil and U.dist(job.stepTo[1], job.stepTo[2], zx, zy) > 0.35
                local fresh = job.stepTo == nil or job.stepToId ~= downedNear.id
                if fresh or moved or not P.isBusy(player) then
                    if not fresh and not moved then job.onTop[downedNear.id] = tries + 1 end
                    ISTimedActionQueue.clear(player)
                    ISTimedActionQueue.add(ISPathFindAction:pathToLocationF(player, zx, zy, zzz))
                    job.stepTo = { zx, zy }
                    job.stepToId = downedNear.id
                end
                if downedNear.dist > range then return nil end
            elseif job.stepTo and P.isBusy(player) then
                -- уже на теле: остановиться
                ISTimedActionQueue.clear(player)
                job.stepTo = nil
            end
            -- бить, только стоя у головы (или если подойти так и не вышло)
            -- вплотную к телу (меньше 0.75) тоже бить: стоять на нём не обязательно, лишь бы достать ногой
            local close = downedNear.dist <= 0.75
            if (hd <= 0.6 or close or tries >= maxTries) and downedNear.dist <= range + 0.3 and now - job.lastAttackMs > interval then
                local ok
                ok = L.finishDowned(player, downedNear.obj, args.finish or "stomp")
                if ok then job.lastAttackMs = now end
            end
            return nil
        end
        local z = target.obj
        -- лежачий или ползущий зомби сам не подойдёт: идти к нему вплотную и добивать
        local downed = target.on_floor or target.crawling
        if downed then range = range + 0.2 end
        job.step = "target " .. tostring(target.id) .. " at " .. tostring(target.dist) .. " tiles, killed " .. k
        job.stepUI = T("UI_PZBridge_StepTarget", tostring(target.id), target.dist, k)
        -- зомби за закрытой дверью: бить в дверь и ждать бессмысленно, засада (открыть и толкнуть)
        if not downed and target.dist < 3.5 and (job.amb or L.doorBetween(player, z)) then
            if job.mover then job.mover:cancel(player); job.mover = nil end
            if L.doorAmbush(player, job, z, now, target.id) then return nil end
            if not job.amb and L.doorBetween(player, z) then
                pcall(player.faceThisObject, player, z)
                return nil
            end
        end
        if target.dist > range then
            -- зомби сам идёт ко мне: стоять и ждать, иначе подходить
            -- но если он застрял (стоит на месте больше 4 с), он не придёт: идти к нему самому
            local stuck = false
            if target.targeting and target.dist < 3.5 and not downed then
                local sw = job.stuckWait
                if not sw or sw.id ~= target.id or U.dist(sw.x, sw.y, target.x, target.y) > 0.5 then
                    job.stuckWait = { id = target.id, x = target.x, y = target.y, t = now }
                elseif now - sw.t > 4000 then
                    stuck = true
                end
            end
            if target.targeting and target.dist < 3.5 and not downed and not stuck then
                if job.mover then job.mover:cancel(player); job.mover = nil end
                pcall(player.faceThisObject, player, z)
                return nil
            end
            -- вплотную (до 2.5 клетки), но удар не достаёт: шаг по точным координатам на дистанцию удара
            -- (ходьба по клеткам считает соседнюю клетку «пришёл», а с неё удар не достаёт)
            if target.dist <= 2.5 and not downed then
                if job.mover then job.mover:cancel(player); job.mover = nil end
                local zx, zy = z:getX(), z:getY()
                local px, py = player:getX(), player:getY()
                local d = math.max(0.01, U.dist(px, py, zx, zy))
                local want = math.max(0.5, range - 0.35)
                local tx, ty = zx + (px - zx) / d * want, zy + (py - zy) / d * want
                local moved = job.closeStep and U.dist(job.closeStep[1], job.closeStep[2], tx, ty) > 0.4
                if not job.closeStep or moved or not P.isBusy(player) then
                    job.closeTries = (job.closeTries or 0) + 1
                    if job.closeTries > 12 then
                        job.closeTries = 0
                        job.unreachable = job.unreachable or {}
                        job.unreachable[target.id] = now
                        return nil
                    end
                    ISTimedActionQueue.clear(player)
                    ISTimedActionQueue.add(ISPathFindAction:pathToLocationF(player, tx, ty, z:getZ()))
                    job.closeStep = { tx, ty }
                end
                return nil
            end
            local need = (job.mover == nil) or (job.moverFor ~= target.id)
                or (job.moverAt and U.dist(job.moverAt[1], job.moverAt[2], target.x, target.y) > 1.5)
                or (job.moverDowned ~= downed)
            if need then
                if job.mover then job.mover:cancel(player) end
                job.mover = L.newMover(target.x, target.y, target.z, { mode = (target.dist > 8) and "sneak" or "walk", adjacent = not downed, max_repaths = 2, open_doors = true, close_behind = false })
                job.moverFor = target.id
                job.moverDowned = downed
                job.moverAt = { target.x, target.y }
            end
            local st, why = job.mover:update(player, now, nil)
            if st == "failed" then
                -- до этого зомби не дойти: не строить тот же путь снова
                job.mover = nil
                job.unreachable = job.unreachable or {}
                job.unreachable[target.id] = now
                -- зомби в здании, а персонаж снаружи и пути нет: здание недоступно (заперто)
                if z then
                    local tb = L.buildingOfSquare(z:getCurrentSquare())
                    if tb and tb ~= L.buildingOfSquare(player:getCurrentSquare()) then L.markBlockedBuilding(tb, why) end
                end
                PZBridge.event("target_unreachable", { zombie = target.id, reason = tostring(why) }, "cannot reach zombie " .. tostring(target.id) .. ": " .. tostring(why))
            end
            return nil
        end
        -- в радиусе удара
        if job.mover then job.mover:cancel(player); job.mover = nil end
        if job.closeStep then ISTimedActionQueue.clear(player); job.closeStep = nil; job.closeTries = 0 end
        if now - job.lastAttackMs > interval then
            if L.attack(player, z) then job.lastAttackMs = now end
        end
        return nil
    end
    job.stop = function(job, player)
        if job.mover then job.mover:cancel(player) end
    end
    PZBridge.startJob(job, ctx)
    return "running", "fight: " .. tostring(args["until"] or "clear")
end

---------------------------------------------------------------------------
-- wait: подождать реальные секунды или игровые минуты.
---------------------------------------------------------------------------

function L.startWait(ctx, p, args)
    args = args or {}
    local job = { name = "wait", step = "waiting", stepUI = T("UI_PZBridge_StepWait") }
    local g = L.mergeGuard(args)
    if args.game_minutes then
        local gt = getGameTime()
        job.endHours = gt:getWorldAgeHours() + (args.game_minutes / 60)
    else
        job.endMs = U.nowMs() + (args.seconds or 5) * 1000
    end
    job.update = function(job, player, now)
        if args.interrupt_on_threat ~= false then
            local t = P.threat(player, g)
            if t.danger then return "interrupted", "threat nearby" end
        end
        if job.endMs and now >= job.endMs then return "done", "waited" end
        if job.endHours and getGameTime():getWorldAgeHours() >= job.endHours then return "done", "waited" end
        return nil
    end
    PZBridge.startJob(job, ctx)
    return "running", "waiting"
end

---------------------------------------------------------------------------
-- Отслеживание ванильных действий, поставленных в очередь одной командой.
---------------------------------------------------------------------------

-- step - англ. текст для агента, stepUI - перевод для окна (необязательно).
function L.actionJob(ctx, name, check, step, stepUI)
    local job = { name = name, step = step or name, stepUI = stepUI }
    local pl = PZBridge.player()
    if pl and P.isBusy(pl) then job.seenBusy = true end
    job.update = function(job, player, now)
        local busy = P.isBusy(player)
        if busy then
            job.seenBusy = true
            job.idleSince = nil
            local _, _, cur = P.isBusy(player)
            local suffix = cur and (": " .. tostring(cur)) or ""
            job.step = (step or name) .. suffix
            job.stepUI = (stepUI or step or name) .. suffix
            if now - job.startedMs > 15 * 60 * 1000 then return "failed", "took too long" end
            return nil
        end
        job.idleSince = job.idleSince or now
        if now - job.idleSince < 350 then return nil end
        if check then
            local ok, st, msg, data = pcall(check, job, player)
            -- check поставил действие заново (повторная попытка): ждём дальше
            if ok and st == "continue" then
                job.idleSince = nil
                job.seenBusy = false
                job.startedMs = now
                return nil
            end
            if ok and st then return st, msg, data end
            if not ok then return "error", tostring(st) end
        end
        if not job.seenBusy then return "failed", "action did not start (not available in game)" end
        return "done", "done"
    end
    PZBridge.startJob(job, ctx)
    return "running", step or name
end

return L
