-- PZBridge: машины. Осмотр, посадка, двигатель, багажник и простой автопилот.
--
-- Игра читает руль, газ и тормоз только с клавиатуры или геймпада, из Lua их не
-- подменить. Поэтому автопилот управляет иначе:
--   * скорость: штатный круиз-контроль (setRegulator / setRegulatorSpeed);
--   * поворот: боковой толчок в нос машины (addImpulse), шины гасят боковое
--     движение, и машина поворачивает. Сила растёт с массой и скоростью;
--   * тормоз: setForceBrake.
-- Подход описан в открытом моде Minidoracat AutoDrive (MIT); здесь своя упрощённая
-- реализация для медленной езды (до ~30 км/ч) по открытой местности.

require "PZBridge/PZB_Tools"

local U = PZBridge.U
local S = PZBridge.S
local P = PZBridge.P
local L = PZBridge.L
local Tool = PZBridge.tool
local T = PZBridge.T

local V = {}
PZBridge.V = V

local function num(v) return tonumber(v) end

---------------------------------------------------------------------------
-- Поиск и описание машин
---------------------------------------------------------------------------

local function cellVehicles()
    local out = {}
    local vs = getCell() and getCell():getVehicles()
    if not vs then return out end
    if vs.size and vs.get then
        for i = 0, vs:size() - 1 do out[#out + 1] = vs:get(i) end
    elseif vs.iterator then
        local it = vs:iterator()
        while it:hasNext() do out[#out + 1] = it:next() end
    end
    return out
end

function V.byId(id)
    id = tonumber(id)
    for _, v in ipairs(cellVehicles()) do
        if U.try(v, "getSqlId") == id or U.try(v, "getId") == id then return v end
    end
    return nil
end

function V.nearest(p, radius)
    local best, bd
    for _, v in ipairs(cellVehicles()) do
        local d = U.dist(v:getX(), v:getY(), p:getX(), p:getY())
        if d <= (radius or 30) and (not bd or d < bd) then best, bd = v, d end
    end
    return best, bd
end

local function partInfo(v, id)
    local part = U.try(v, "getPartById", id)
    if not part then return nil end
    return part
end

function V.info(v, p)
    local key = nil
    if p then
        for _, it in ipairs(P.inventoryItems(p)) do
            if U.try(it, "getKeyId") ~= nil and U.try(it, "getKeyId") == U.try(v, "getKeyId") then key = it; break end
        end
    end
    local gas = partInfo(v, "GasTank")
    local bat = partInfo(v, "Battery")
    local eng = partInfo(v, "Engine")
    local trunk = partInfo(v, "TruckBed") or partInfo(v, "TrunkDoor")
    local batItem = bat and U.try(bat, "getInventoryItem")
    local info = {
        id = U.try(v, "getSqlId"),
        name = tostring(U.try(v, "getScriptName") or "?"),
        x = U.round(v:getX(), 1), y = U.round(v:getY(), 1), z = math.floor(v:getZ()),
        dist = p and U.round(U.dist(v:getX(), v:getY(), p:getX(), p:getY()), 1) or nil,
        fuel_pct = U.round((U.try(v, "getRemainingFuelPercentage") or 0), 0),
        battery = batItem and U.round((U.try(batItem, "getCurrentUsesFloat") or U.try(batItem, "getUsedDelta") or 0) * 100, 0) or 0,
        battery_live = U.try(v, "hasLiveBattery") == true,
        engine_condition = eng and U.try(eng, "getCondition") or nil,
        engine_running = U.try(v, "isEngineRunning") == true,
        speed_kmh = U.round(U.try(v, "getCurrentSpeedKmHour") or 0, 1),
        have_key = key ~= nil,
        key_in_ignition = U.try(v, "isKeysInIgnition") == true,
        hotwired = U.try(v, "isHotwired") == true,
        trunk = trunk and V.trunkId(v) or nil,
        driver = p and U.try(v, "isDriver", p) == true or false,
    }
    if gas then
        info.fuel_l = U.round(U.try(gas, "getContainerContentAmount") or 0, 1)
        info.fuel_cap = U.try(gas, "getContainerCapacity")
    end
    -- все контейнеры машины (сиденья, бардачок, кузов): лут бывает и на сиденьях
    local conts = U.array({})
    local n = U.try(v, "getPartCount") or 0
    for i = 0, n - 1 do
        local part = v:getPartByIndex(i)
        local c = part and U.try(part, "getItemContainer")
        if c and not string.find(tostring(U.try(part, "getId") or ""), "GasTank", 1, true) then
            local cnt = c:getItems():size()
            conts[#conts + 1] = { id = "vehicle," .. tostring(v:getSqlId()) .. "," .. tostring(part:getId()),
                part = tostring(part:getId()), items = cnt }
        end
    end
    info.containers = conts
    return info
end

-- Id багажника для take/transfer: vehicle,<sqlId>,<partId>
function V.trunkId(v)
    for _, pid in ipairs({ "TruckBed", "TruckBedOpen", "TrunkDoor" }) do
        local part = U.try(v, "getPartById", pid)
        if part and U.try(part, "getItemContainer") then return "vehicle," .. tostring(v:getSqlId()) .. "," .. pid end
    end
    return nil
end

-- Расширяем P.resolveContainer: контейнеры машины.
local baseResolve = P.resolveContainer
function P.resolveContainer(cid)
    local vid, pid = string.match(tostring(cid), "^vehicle,(%-?%d+),([%w_]+)$")
    if vid then
        local v = V.byId(vid)
        local part = v and U.try(v, "getPartById", pid)
        local c = part and U.try(part, "getItemContainer")
        if c then return c, v, v:getSquare() end
        return nil
    end
    return baseResolve(cid)
end

---------------------------------------------------------------------------
-- Инструменты: осмотр, посадка, двигатель, выход
---------------------------------------------------------------------------

Tool("vehicles", { kind = "control", params = { "radius" }, fn = function(a, ctx, p)
    local r = num(a.radius) or 40
    local list = U.array({})
    for _, v in ipairs(cellVehicles()) do
        local d = U.dist(v:getX(), v:getY(), p:getX(), p:getY())
        if d <= r then list[#list + 1] = V.info(v, p) end
    end
    table.sort(list, function(x, y) return (x.dist or 0) < (y.dist or 0) end)
    ctx.data = { vehicles = list }
    return "ok", #list .. " vehicles within " .. r, ctx.data
end })

local function pickVehicle(a, p)
    if a.vehicle_id or a.id then
        local v = V.byId(a.vehicle_id or a.id)
        if not v then return nil, "vehicle not found (id " .. tostring(a.vehicle_id or a.id) .. ")" end
        return v
    end
    local cur = p:getVehicle()
    if cur then return cur end
    local v = V.nearest(p, num(a.radius) or 20)
    if not v then return nil, "no vehicle nearby" end
    return v
end

Tool("enter_vehicle", { params = { "vehicle_id" }, fn = function(a, ctx, p)
    if p:getVehicle() then return "ok", "already in a vehicle" end
    local v, err = pickVehicle(a, p)
    if not v then return "error", err end
    local seat = num(a.seat) or 0
    ISVehicleMenu.onEnter(p, v, seat)
    return L.actionJob(ctx, "enter_vehicle", function(job, pl)
        if pl:getVehicle() == v then return "done", "in the vehicle, seat " .. seat, V.info(v, pl) end
        return "failed", "could not get in (locked doors? blocked?)"
    end, "getting into the vehicle", T("UI_PZBridge_StepVehicle"))
end })

Tool("exit_vehicle", { params = {}, fn = function(a, ctx, p)
    local v = p:getVehicle()
    if not v then return "ok", "not in a vehicle" end
    V.stopDrive("exit")
    ISVehicleMenu.onExit(p)
    return L.actionJob(ctx, "exit_vehicle", function(job, pl)
        if not pl:getVehicle() then return "done", "out of the vehicle" end
        return "failed", "could not get out"
    end, "getting out", T("UI_PZBridge_StepVehicle"))
end })

Tool("start_engine", { params = {}, fn = function(a, ctx, p)
    local v = p:getVehicle()
    if not v or not v:isDriver(p) then return "error", "not in the driver seat (enter_vehicle first)" end
    if v:isEngineRunning() then return "ok", "engine already running" end
    -- двигатель заводится не всегда с первого раза (зависит от состояния): ждём, пока стартер
    -- докрутит, и пробуем снова до tries раз
    local maxTries = num(a.tries) or 5
    ISVehicleMenu.onStartEngine(p)
    return L.actionJob(ctx, "start_engine", function(job, pl)
        if v:isEngineRunning() then return "done", "engine running after " .. (job.tries or 1) .. " tries", V.info(v, pl) end
        local now = U.nowMs()
        job.t0 = job.t0 or now
        local st = tostring(U.try(v, "getEngineState") or "")
        local cranking = string.find(st, "Start", 1, true) ~= nil
        if (cranking and now - job.t0 < 6000) or now - job.t0 < 2500 then return "continue" end
        job.tries = (job.tries or 1) + 1
        if job.tries <= maxTries and pl:getVehicle() == v then
            job.t0 = nil
            ISVehicleMenu.onStartEngine(pl)
            return "continue"
        end
        return "failed", "engine did not start after " .. maxTries .. " tries (no key, dead battery, no fuel or a bad engine)", V.info(v, pl)
    end, "starting the engine", T("UI_PZBridge_StepVehicle"))
end })

Tool("stop_engine", { params = {}, fn = function(a, ctx, p)
    local v = p:getVehicle()
    if not v or not v:isDriver(p) then return "error", "not in the driver seat" end
    V.stopDrive("stop_engine")
    if not v:isEngineRunning() then return "ok", "engine already off" end
    ISVehicleMenu.onShutOff(p)
    return L.actionJob(ctx, "stop_engine", nil, "stopping the engine", T("UI_PZBridge_StepVehicle"))
end })

---------------------------------------------------------------------------
-- Автопилот
---------------------------------------------------------------------------

local MULT_NORM = 0.8      -- getMultiplier при 60 к/с
local STRENGTH = 1.8       -- сила поворота
local MASS_K = 0.00015     -- добавка силы на (км/ч)^2 и кг
local MASS_BASE = 0.7      -- сила на кг на месте
local IMPULSE_SCALE = 10
local ARM = 2.0            -- точка приложения: нос машины, м
local KP = 3.0             -- поворот на радиан ошибки курса
local STEER_MAX = 2.5

local drive = nil          -- текущая поездка (одна)

function V.stopDrive(reason)
    if not drive then return end
    local v = drive.v
    pcall(v.setRegulator, v, false)
    pcall(v.setForceBrake, v)
    drive.stopped = reason or "stopped"
    drive = nil
end

local function forward(v)
    local out = BaseVehicle.allocVector3f()
    v:getForwardVector(out)
    local fx, fy = out:x(), out:z()
    BaseVehicle.releaseVector3f(out)
    local l = math.sqrt(fx * fx + fy * fy)
    if l < 1e-6 then return 0, 0 end
    return fx / l, fy / l
end

-- Каждый кадр: один толчок в нос по ошибке курса.
-- Задний ход: управлять с клавиатуры нельзя, поэтому толкаем машину назад импульсом
-- в центр, подбирая силу по скорости (пока машина не поехала назад ~4 км/ч).
local function reverseFrame(d, v)
    local r = d.reverse
    local kmh = v:getCurrentSpeedKmHour() or 0
    if kmh < -4 then return end
    local fx, fy = forward(v)
    if fx == 0 and fy == 0 then return end
    local mass = U.try(v, "getMass") or 1200
    local mult = getGameTime():getMultiplier()
    if mult < 0.1 then mult = 0.1 elseif mult > 3 then mult = 3 end
    if kmh > -1 then r.k = math.min((r.k or 0.02) * 1.12, 3.0) end
    local F = r.k * mass * IMPULSE_SCALE * (mult / MULT_NORM)
    local imp = BaseVehicle.allocVector3f()
    local rel = BaseVehicle.allocVector3f()
    imp:set(-F * fx, 0, -F * fy)
    rel:set(0, 0, 0)
    v:addImpulse(imp, rel)
    BaseVehicle.releaseVector3f(imp)
    BaseVehicle.releaseVector3f(rel)
end

-- Руль толчками, но как у машины: пара сил (нос в одну сторону, хвост в другую) даёт
-- чистый поворот без сдвига вбок. Желаемая скорость поворота ограничена, как у машины
-- с радиусом разворота ~5 м, и растёт со скоростью; стоящую машину не крутим. Сила
-- пропорциональна разнице желаемой и измеренной скорости поворота, поэтому её не
-- раскачивает: лишний поворот гасится тем же механизмом.
local TURN_R = 5.0      -- радиус разворота, м
local KHEAD = 1.6       -- желаемая скорость поворота на радиан ошибки курса
local KYAW = 1.3        -- сила на (рад/с) разницы, на кг

local function headingOf(fx, fy) return math.atan2(fy, fx) end

local function steerFrame()
    local d = drive
    if not d then return end
    local v = d.v
    if not v or isGamePaused() then return end
    if d.reverse then d.prevHead = nil; reverseFrame(d, v); return end
    local tx, ty = d.tx, d.ty
    local vx, vy = v:getX(), v:getY()
    local dx, dy = tx - vx, ty - vy
    local dist = math.sqrt(dx * dx + dy * dy)
    local fx, fy = forward(v)
    if fx == 0 and fy == 0 then return end
    local now = U.nowMs()
    local head = headingOf(fx, fy)
    -- измеренная скорость поворота (рад/с)
    local rate = 0
    if d.prevHead and d.prevT and now > d.prevT then
        local dh = head - d.prevHead
        if dh > math.pi then dh = dh - 2 * math.pi elseif dh < -math.pi then dh = dh + 2 * math.pi end
        rate = dh / ((now - d.prevT) / 1000)
    end
    d.prevHead, d.prevT = head, now
    if dist < 0.5 then return end
    local ux, uy = dx / dist, dy / dist
    local cross = fx * uy - fy * ux
    local dot = fx * ux + fy * uy
    local err = math.atan2(cross, dot)
    d.err = err
    local kmh = math.abs(v:getCurrentSpeedKmHour() or 0)
    if kmh < 2.5 then return end
    local ms = kmh / 3.6
    local maxRate = ms / TURN_R
    local want = KHEAD * err
    if want > maxRate then want = maxRate elseif want < -maxRate then want = -maxRate end
    -- знак измеренной скорости согласуем со знаком ошибки через d.sign (калибровка)
    local diff = want - rate * d.sign
    if math.abs(diff) < 0.02 then return end
    local mass = U.try(v, "getMass") or 1200
    local mult = getGameTime():getMultiplier()
    if mult < 0.1 then mult = 0.1 elseif mult > 3 then mult = 3 end
    local F = KYAW * diff * mass * IMPULSE_SCALE * (mult / MULT_NORM) * 0.5
    local lim = 3.0 * mass * IMPULSE_SCALE * (mult / MULT_NORM)
    if F > lim then F = lim elseif F < -lim then F = -lim end
    F = F * d.sign
    local px, py = -fy, fx
    local imp = BaseVehicle.allocVector3f()
    local rel = BaseVehicle.allocVector3f()
    -- нос
    imp:set(F * px, 0, F * py)
    rel:set(ARM * fx, 0, ARM * fy)
    v:addImpulse(imp, rel)
    -- хвост в обратную сторону
    imp:set(-F * px, 0, -F * py)
    rel:set(-ARM * fx, 0, -ARM * fy)
    v:addImpulse(imp, rel)
    BaseVehicle.releaseVector3f(imp)
    BaseVehicle.releaseVector3f(rel)
end
Events.OnTick.Add(function() pcall(steerFrame) end)

-- Зомби впереди по курсу в пределах dist.
local function zombiesAhead(v, distMax)
    local fx, fy = forward(v)
    local n, nearest = 0, nil
    for _, z in ipairs(P.zombies(getPlayer(), distMax + 5, false)) do
        local dx, dy = z.x - v:getX(), z.y - v:getY()
        local along = dx * fx + dy * fy
        local side = math.abs(dx * -fy + dy * fx)
        if along > 0 and along < distMax and side < 2.5 then
            n = n + 1
            if not nearest or along < nearest then nearest = along end
        end
    end
    return n, nearest
end

---------------------------------------------------------------------------
-- Маршрут для машины: A* по клеткам. Машина шириной ~2 клетки, поэтому клетка годится,
-- только если свободны она и её 8 соседей (нет стен, деревьев, твёрдых предметов,
-- воды, помещений), а переход в соседнюю клетку не перекрыт стеной, забором, окном
-- или дверью (и по бокам тоже). Асфальт дешевле травы. Чужие машины - препятствия.
---------------------------------------------------------------------------

local function isRoadSq(sq)
    local f = sq:getFloor()
    local spr = f and U.try(f, "getSprite")
    local n = spr and U.try(spr, "getName")
    if not n then return false end
    n = string.lower(tostring(n))
    return string.find(n, "street", 1, true) ~= nil or string.find(n, "road", 1, true) ~= nil
end

local function edgeBlocked(a, b)
    if not a or not b then return true end
    return a:isBlockedTo(b) or a:isWallTo(b) or a:isWindowTo(b) or a:isDoorTo(b) or a:isHoppableTo(b)
end

function V.planRoute(v, tx, ty, opts)
    opts = opts or {}
    local cell = getCell()
    local z = math.floor(v:getZ())
    local sx, sy = math.floor(v:getX()), math.floor(v:getY())
    tx, ty = math.floor(tx), math.floor(ty)
    local margin = opts.margin or 12
    local minx, maxx = math.min(sx, tx) - margin, math.max(sx, tx) + margin
    local miny, maxy = math.min(sy, ty) - margin, math.max(sy, ty) + margin
    local W, H = maxx - minx + 1, maxy - miny + 1
    if W * H > 160000 then return nil, "too far for one route (over ~400x400 tiles): drive in legs" end
    local function key(x, y) return (x - minx) * H + (y - miny) end
    -- чужие машины
    -- чужие машины: прямоугольник по их курсу (длина ~4.6, ширина ~2 клетки), а не квадрат:
    -- на улице с машинами вдоль обочины квадраты перекрывали проезд целиком
    local vehBlock = {}
    for _, o in ipairs(cellVehicles()) do
        if o ~= v then
            local ox, oy = o:getX(), o:getY()
            local fx, fy = forward(o)
            if fx == 0 and fy == 0 then fx, fy = 1, 0 end
            local hl, hw = 2.4, 1.1
            for cx = math.floor(ox) - 3, math.floor(ox) + 3 do
                for cy = math.floor(oy) - 3, math.floor(oy) + 3 do
                    local dx, dy = cx + 0.5 - ox, cy + 0.5 - oy
                    local along = math.abs(dx * fx + dy * fy)
                    local side = math.abs(-dx * fy + dy * fx)
                    if along <= hl + 0.35 and side <= hw + 0.35 then vehBlock[key(cx, cy)] = true end
                end
            end
        end
    end
    local avoid = opts.avoid or {}
    local freeC = {}
    local function free(x, y)
        if x < minx or x > maxx or y < miny or y > maxy then return false end
        local k = key(x, y)
        local c = freeC[k]
        if c ~= nil then return c end
        local sq = cell:getGridSquare(x, y, z)
        local ok = sq ~= nil and sq:getFloor() ~= nil and not vehBlock[k]
        if ok and (sq:isSolid() or sq:isSolidTrans() or sq:HasTree()) then ok = false end
        if ok and sq:getRoom() then ok = false end
        if ok then
            local props = sq:getProperties()
            if props and IsoFlagType and props.has and props:has(IsoFlagType.water) then ok = false end
        end
        freeC[k] = ok
        return ok
    end
    local carC = {}
    local function carOK(x, y)
        local k = key(x, y)
        local c = carC[k]
        if c ~= nil then return c end
        local ok = free(x, y)
        if ok then
            for dx = -1, 1 do
                for dy = -1, 1 do
                    if not free(x + dx, y + dy) then ok = false; break end
                end
                if not ok then break end
            end
        end
        if ok then
            -- стены и заборы внутри квадрата 3x3 вокруг клетки
            local c0 = cell:getGridSquare(x, y, z)
            for _, d in ipairs({ { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } }) do
                if edgeBlocked(c0, cell:getGridSquare(x + d[1], y + d[2], z)) then ok = false; break end
            end
        end
        carC[k] = ok
        return ok
    end
    -- переход между соседними клетками: ребро и боковые рёбра (ширина машины)
    local function canStep(x, y, nx, ny)
        local dx, dy = nx - x, ny - y
        if dx ~= 0 and dy ~= 0 then
            return canStep(x, y, x + dx, y) and canStep(x, y, x, y + dy)
        end
        local px, py = dy, dx -- перпендикуляр
        for o = -1, 1 do
            local a = cell:getGridSquare(x + px * o, y + py * o, z)
            local b = cell:getGridSquare(nx + px * o, ny + py * o, z)
            if edgeBlocked(a, b) then return false end
        end
        return true
    end
    -- цель: ближайшая годная клетка в радиусе 4 от точки
    local goalR = opts.goal_radius or 4
    local function isGoal(x, y) return math.abs(x - tx) <= goalR and math.abs(y - ty) <= goalR and carOK(x, y) end
    -- двоичная куча
    local heap, hn = {}, 0
    local function push(f, k)
        hn = hn + 1
        heap[hn] = { f, k }
        local i = hn
        while i > 1 do
            local p2 = math.floor(i / 2)
            if heap[p2][1] <= heap[i][1] then break end
            heap[p2], heap[i] = heap[i], heap[p2]
            i = p2
        end
    end
    local function pop()
        if hn == 0 then return nil end
        local top = heap[1]
        heap[1] = heap[hn]; heap[hn] = nil; hn = hn - 1
        local i = 1
        while true do
            local l, r, m = i * 2, i * 2 + 1, i
            if l <= hn and heap[l][1] < heap[m][1] then m = l end
            if r <= hn and heap[r][1] < heap[m][1] then m = r end
            if m == i then break end
            heap[m], heap[i] = heap[i], heap[m]
            i = m
        end
        return top
    end
    local g, from, closed = {}, {}, {}
    local function h(x, y) local a, b = x - tx, y - ty; return math.sqrt(a * a + b * b) end
    local sk = key(sx, sy)
    g[sk] = 0
    push(h(sx, sy), sk)
    local dirs = { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 }, { 1, 1 }, { 1, -1 }, { -1, 1 }, { -1, -1 } }
    local found, expanded = nil, 0
    local maxExp = opts.max_expand or 25000
    while true do
        local top = pop()
        if not top then break end
        local k = top[2]
        if not closed[k] then
            closed[k] = true
            expanded = expanded + 1
            if expanded > maxExp then break end
            local x, y = minx + math.floor(k / H), miny + (k % H)
            if isGoal(x, y) then found = k; break end
            -- у старта (машина стоит у забора) достаточно просто свободной клетки
            local nearStart = math.abs(x - sx) <= 2 and math.abs(y - sy) <= 2
            for _, d in ipairs(dirs) do
                local nx, ny = x + d[1], y + d[2]
                local nk = key(nx, ny)
                if not closed[nk] and (carOK(nx, ny) or (nearStart and free(nx, ny))) and canStep(x, y, nx, ny) then
                    local sq = cell:getGridSquare(nx, ny, z)
                    local step = (d[1] ~= 0 and d[2] ~= 0) and 1.414 or 1
                    local cost = step * ((sq and isRoadSq(sq)) and 1 or 2.2)
                    for _, av in ipairs(avoid) do
                        local ax, ay = math.abs(nx - av[1]), math.abs(ny - av[2])
                        if ax <= 1 and ay <= 1 then cost = cost + 1000
                        elseif ax <= 3 and ay <= 3 then cost = cost + 25 end
                    end
                    local ng = g[k] + cost
                    if not g[nk] or ng < g[nk] then
                        g[nk] = ng
                        from[nk] = k
                        push(ng + h(nx, ny), nk)
                    end
                end
            end
        end
    end
    if not found then
        -- ближе всего к цели, куда можно доехать: подсказка для промежуточной точки
        local bk, bd
        for k2 in pairs(closed) do
            local x2, y2 = minx + math.floor(k2 / H), miny + (k2 % H)
            local d2 = h(x2, y2)
            if not bd or d2 < bd then bk, bd = k2, d2 end
        end
        local hint = ""
        if bk then hint = ", closest reachable " .. (minx + math.floor(bk / H)) .. "," .. (miny + (bk % H)) .. " (" .. math.floor(bd) .. " tiles short)" end
        return nil, "no drivable route found (blocked by fences, walls or cars; " .. expanded .. " tiles checked" .. hint .. ")"
    end
    local rev = {}
    local k = found
    while k do
        rev[#rev + 1] = { minx + math.floor(k / H) + 0.5, miny + (k % H) + 0.5 }
        k = from[k]
    end
    local path = {}
    for i = #rev, 1, -1 do path[#path + 1] = rev[i] end
    return path, expanded
end

-- drive_to: ехать к точке по маршруту (V.planRoute), следуя за точкой на несколько
-- клеток впереди по маршруту. Застряли - сдать назад и построить маршрут заново,
-- обходя место, где застряли. route=false - старая езда по прямой (или path=[[x,y],...]).
local function closestIdx(path, from, x, y)
    local best, bd = from, nil
    for i = math.max(1, from), math.min(#path, from + 25) do
        local d = U.dist(path[i][1], path[i][2], x, y)
        if not bd or d < bd then best, bd = i, d end
    end
    return best, bd
end

local function lookahead(path, idx, x, y, L)
    for i = idx, #path do
        if U.dist(path[i][1], path[i][2], x, y) >= L then return path[i][1], path[i][2], i end
    end
    return path[#path][1], path[#path][2], #path
end

-- насколько круто поворачивает маршрут впереди (радианы)
local function turnAhead(path, idx, n)
    local a = path[idx]
    local b = path[math.min(#path, idx + math.floor(n / 2))]
    local c = path[math.min(#path, idx + n)]
    if not a or not b or not c then return 0 end
    local x1, y1, x2, y2 = b[1] - a[1], b[2] - a[2], c[1] - b[1], c[2] - b[2]
    local l1, l2 = math.sqrt(x1 * x1 + y1 * y1), math.sqrt(x2 * x2 + y2 * y2)
    if l1 < 0.1 or l2 < 0.1 then return 0 end
    local cosv = (x1 * x2 + y1 * y2) / (l1 * l2)
    if cosv > 1 then cosv = 1 elseif cosv < -1 then cosv = -1 end
    return math.acos(cosv)
end

Tool("drive_to", { params = { "x", "y" }, fn = function(a, ctx, p)
    local v = p:getVehicle()
    if not v or not v:isDriver(p) then return "error", "not in the driver seat (enter_vehicle, start_engine first)" end
    if not v:isEngineRunning() then return "error", "engine is off (start_engine)" end
    local maxKmh = math.min(num(a.max_kmh) or 15, 60)
    local arrive = num(a.arrive) or 4
    local gx, gy = num(a.x), num(a.y)
    local route = a.route ~= false and gx and gy and type(a.path) ~= "table"
    local pts = {}
    local avoid = {}
    -- дальняя цель: маршрут строится отрезками до 40 клеток (дальше карта не загружена)
    local LEG = 40
    local function legTarget(vx, vy)
        local d = U.dist(vx, vy, gx, gy)
        if d <= LEG then return gx, gy, true end
        return vx + (gx - vx) / d * LEG, vy + (gy - vy) / d * LEG, false
    end
    local function plan(vx, vy)
        local lx, ly, final = legTarget(vx, vy)
        -- сначала узкая рамка вокруг отрезка, не нашлось - шире (выезд со двора бывает в обход)
        local path, info
        for _, m in ipairs({ 12, 35 }) do
            local ok, p1, i1 = pcall(V.planRoute, v, lx, ly, { avoid = avoid, goal_radius = final and 4 or 7, margin = m, max_expand = m > 12 and 40000 or 25000 })
            if not ok then return nil, "route error: " .. tostring(p1) end
            path, info = p1, i1
            if path then break end
        end
        return path, info, final
    end
    local legFinal = true
    if route then
        local path, info, final = plan(v:getX(), v:getY())
        if not path then return "error", info end
        pts, legFinal = path, final
    else
        if type(a.path) == "table" then
            for _, pt in ipairs(a.path) do
                if type(pt) == "table" and num(pt[1]) and num(pt[2]) then pts[#pts + 1] = { num(pt[1]), num(pt[2]) } end
            end
        end
        if gx and gy then pts[#pts + 1] = { gx, gy } end
    end
    if #pts == 0 then return "error", "x,y or path required" end
    gx, gy = gx or pts[#pts][1], gy or pts[#pts][2]
    V.stopDrive("replaced")
    drive = { v = v, pts = pts, i = 1, tx = pts[1][1], ty = pts[1][2], sign = 1, parity = 1,
              calib = { t = U.nowMs(), err = nil, flips = 0 }, slowSince = nil, route = route, reverses = 0,
              legFinal = legFinal, lastPlan = U.nowMs() }
    pcall(v.setRegulator, v, true)
    pcall(v.setRegulatorSpeed, v, math.min(8, maxKmh))
    PZBridge.event("drive_route", { tiles = #pts, routed = route == true }, route and ("route of " .. #pts .. " tiles") or "straight driving")
    local job = { name = "drive_to", step = "driving", stepUI = T("UI_PZBridge_StepDrive") }
    job.update = function(job, player, now)
        local d = drive
        if not d then return "interrupted", "drive stopped" end
        if player:getVehicle() ~= v then V.stopDrive("left vehicle"); return "failed", "not in the vehicle any more" end
        if not v:isEngineRunning() then V.stopDrive("engine off"); return "failed", "engine stopped (out of fuel?)" end
        local vx, vy = v:getX(), v:getY()
        local kmh = math.abs(v:getCurrentSpeedKmHour() or 0)
        local goalDist = U.dist(vx, vy, gx, gy)
        local endNear = false
        if d.route and d.legFinal then
            local last = d.pts[#d.pts]
            endNear = U.dist(vx, vy, last[1], last[2]) <= 2.5
        end
        if goalDist <= arrive or endNear then
            V.stopDrive("arrived")
            return "done", "arrived at " .. math.floor(gx) .. "," .. math.floor(gy), V.info(v, player)
        end
        -- задний ход после застревания: 2 секунды или 2.5 клетки назад, потом новый маршрут
        if d.reverse then
            local r = d.reverse
            local moved = U.dist(vx, vy, r.x, r.y)
            job.step = "reversing " .. U.round(moved, 1) .. " tiles"
            if moved >= 2.5 or now - r.t > 2500 then
                d.reverse = nil
                if d.route then
                    local path, info, final = plan(vx, vy)
                    if not path then V.stopDrive("no route"); return "failed", "stuck and no other route: " .. tostring(info), V.info(v, player) end
                    d.pts, d.i, d.legFinal, d.lastPlan = path, 1, final, now
                    PZBridge.event("drive_route", { tiles = #path, replanned = true }, "new route of " .. #path .. " tiles")
                end
                pcall(v.setRegulator, v, true)
                d.slowSince = nil
            end
            return nil
        end
        local turn = 0
        if d.route then
            local idx = closestIdx(d.pts, d.i, vx, vy)
            d.i = idx
            -- конец отрезка близко, а до цели далеко: следующий отрезок
            local last = d.pts[#d.pts]
            if not d.legFinal and U.dist(vx, vy, last[1], last[2]) < 8 and now - d.lastPlan > 2000 then
                d.lastPlan = now
                local path, _, final = plan(vx, vy)
                if path and #path > 3 then d.pts, d.i, idx, d.legFinal = path, 1, 1, final end
            end
            local L = 5 + kmh / 4
            d.tx, d.ty = lookahead(d.pts, idx, vx, vy, L)
            turn = turnAhead(d.pts, idx, 8)
        else
            local dist = U.dist(vx, vy, d.tx, d.ty)
            if dist <= math.max(arrive, 6) and d.i < #d.pts then
                d.i = d.i + 1
                d.tx, d.ty = d.pts[d.i][1], d.pts[d.i][2]
            end
        end
        -- автонастройка знака толчка: если ошибка курса растёт при повороте, знак наоборот
        local err = math.abs(d.err or 0)
        if now - d.calib.t > 700 then
            -- с рулём по скорости поворота знак известен из геометрии: прежняя подстройка по росту
            -- ошибки курса срабатывала на манёврах и разворачивала машину не в ту сторону
            if false and d.calib.err and err > 0.35 and kmh > 3 and err > d.calib.err + 0.12 and d.calib.flips < 3 then
                d.sign = -d.sign
                d.calib.flips = d.calib.flips + 1
                PZBridge.event("drive_calibrate", { sign = d.sign }, "steering sign flipped")
            end
            d.calib.t, d.calib.err = now, err
        end
        -- маршрут уходит назад (машина стоит носом в забор): сначала немного сдать назад
        if d.route and err > 2.0 and kmh < 3 and (d.backTries or 0) < 2 then
            d.backTries = (d.backTries or 0) + 1
            pcall(v.setRegulator, v, false)
            d.reverse = { t = now, x = vx, y = vy, k = 0.02 }
            PZBridge.event("drive_reverse", { reason = "route starts behind" }, "the route goes behind the car: reversing first")
            return nil
        end
        -- скорость: медленно при ошибке курса, перед поворотом маршрута, у цели и перед зомби
        local target = maxKmh
        if err > 0.6 then target = math.min(target, 7) elseif err > 0.3 then target = math.min(target, 12) end
        if turn > 0.9 then target = math.min(target, 8) elseif turn > 0.4 then target = math.min(target, 12) end
        if goalDist < 15 then target = math.min(target, 9) end
        local zn, zd = zombiesAhead(v, 14)
        if zn > 0 then
            if zn >= 3 or (zd and zd < 4) then target = 0 else target = math.min(target, 6) end
        end
        if target <= 0 then
            pcall(v.setRegulator, v, false)
            pcall(v.setForceBrake, v)
        else
            if not v:isRegulator() then pcall(v.setRegulator, v, true) end
            pcall(v.setRegulatorSpeed, v, math.max(5, math.floor(target)))
        end
        -- застряли: скорость почти ноль 3 секунды, а ехать надо -> назад и в обход
        if kmh < 1.5 and target > 0 then
            d.slowSince = d.slowSince or now
            if now - d.slowSince > 3000 then
                if d.reverses >= 4 then
                    V.stopDrive("stuck")
                    return "failed", "stuck 4 times; get out or drive this part yourself", V.info(v, player)
                end
                d.reverses = d.reverses + 1
                local fx, fy = forward(v)
                avoid[#avoid + 1] = { math.floor(vx + fx * 3), math.floor(vy + fy * 3) }
                pcall(v.setRegulator, v, false)
                d.reverse = { t = now, x = vx, y = vy, k = 0.02 }
                PZBridge.event("drive_reverse", { n = d.reverses }, "stuck: reversing and looking for another way")
                return nil
            end
        else
            d.slowSince = nil
        end
        job.step = string.format("driving to %d,%d: %.0f m left, %.0f km/h, heading error %.0f deg%s",
            math.floor(gx), math.floor(gy), goalDist, kmh, err * 57.3, zn > 0 and (", zombies ahead " .. zn) or "")
        job.stepUI = T("UI_PZBridge_StepDrive")
        return nil
    end
    job.stop = function(job, player) V.stopDrive("job stopped") end
    PZBridge.startJob(job, ctx)
    return "running", route and ("driving by a route of " .. #pts .. " tiles") or ("driving to " .. math.floor(drive.tx) .. "," .. math.floor(drive.ty))
end })

Tool("stop_vehicle", { kind = "control", params = {}, fn = function(a, ctx, p)
    V.stopDrive("stop_vehicle")
    local v = p:getVehicle()
    if v then pcall(v.setRegulator, v, false); pcall(v.setForceBrake, v) end
    return "ok", "braking"
end })

---------------------------------------------------------------------------
-- Двери машины: изнутри ISLockDoors (кнопка «Запереть двери» в радиальном меню,
-- ISVehiclePartMenu.onLockDoors), снаружи по одной двери с ключом:
-- ISLockVehicleDoor / ISUnlockVehicleDoor (ISVehicleMenu.onLockDoor/onUnlockDoor),
-- подход к двери через ISPathFindAction:pathToVehicleArea.
---------------------------------------------------------------------------

local function lockVehicle(lock)
    local name = lock and "lock_vehicle" or "unlock_vehicle"
    return function(a, ctx, p)
        local stepUI = T(lock and "UI_PZBridge_StepLockVehicle" or "UI_PZBridge_StepUnlockVehicle")
        local inside = p:getVehicle()
        if inside then
            if lock and U.try(inside, "areAllDoorsLocked") == true then return "ok", "doors already locked" end
            if not lock and U.try(inside, "isAnyDoorLocked") ~= true then return "ok", "doors already unlocked" end
            ISVehiclePartMenu.onLockDoors(p, inside, lock)
            return L.actionJob(ctx, name, function(job, pl)
                local any = U.try(inside, "isAnyDoorLocked") == true
                if lock and any then return "done", "doors locked from inside", V.info(inside, pl) end
                if not lock and not any then return "done", "doors unlocked", V.info(inside, pl) end
                return "failed", "doors did not change (broken locks?)"
            end, lock and "locking the doors" or "unlocking the doors", stepUI)
        end
        local v, err = pickVehicle(a, p)
        if not v then return "error", err end
        local parts = {}
        local n = U.try(v, "getMaxPassengers") or 0
        for seat = 0, n - 1 do
            local part = U.try(v, "getPassengerDoor", seat)
            if part and U.try(part, "getDoor") then
                if lock and U.try(v, "canLockDoor", part, p) == true then parts[#parts + 1] = part end
                if not lock and U.try(v, "canUnlockDoor", part, p) == true then parts[#parts + 1] = part; break end
            end
        end
        if #parts == 0 then
            return "error", lock and "no door to lock from outside (need the key, or all locked already)" or "no door to unlock from outside (need the key, or nothing is locked)"
        end
        for _, part in ipairs(parts) do
            ISTimedActionQueue.add(ISPathFindAction:pathToVehicleArea(p, v, part:getArea()))
            if lock then
                ISTimedActionQueue.add(ISLockVehicleDoor:new(p, part))
            else
                ISTimedActionQueue.add(ISUnlockVehicleDoor:new(p, part))
            end
        end
        return L.actionJob(ctx, name, function(job, pl)
            local okN = 0
            for _, part in ipairs(parts) do
                local d = U.try(part, "getDoor")
                if d and (U.try(d, "isLocked") == true) == lock then okN = okN + 1 end
            end
            if okN == #parts then return "done", (lock and "locked " or "unlocked ") .. okN .. " doors", V.info(v, pl) end
            return "failed", (lock and "locked " or "unlocked ") .. okN .. "/" .. #parts .. " doors (could not reach a door?)"
        end, lock and "locking the doors" or "unlocking the doors", stepUI)
    end
end

---------------------------------------------------------------------------
-- Бензин: колонка работает, пока есть свет (getPipedFuelAmount > 0).
---------------------------------------------------------------------------

local function nearestPump(x, y, z, radius)
    local best, bestD
    local cell = getCell()
    local r = math.floor(radius or 10)
    for dx = -r, r do
        for dy = -r, r do
            local sq = cell:getGridSquare(math.floor(x) + dx, math.floor(y) + dy, z)
            if sq then
                local objs = sq:getObjects()
                for i = 0, objs:size() - 1 do
                    local o = objs:get(i)
                    if (U.try(o, "getPipedFuelAmount") or 0) > 0 then
                        local d = U.dist(sq:getX() + 0.5, sq:getY() + 0.5, x, y)
                        if not bestD or d < bestD then best, bestD = o, d end
                    end
                end
            end
        end
    end
    return best, bestD
end

local function gasPercent(v)
    local gt = U.try(v, "getPartById", "GasTank")
    if not gt then return nil end
    local cap = U.try(gt, "getContainerCapacity") or 0
    local amt = U.try(gt, "getContainerContentAmount") or 0
    return cap > 0 and U.round(amt / cap * 100, 0) or nil, gt
end

-- Заправить машину у колонки: машина должна стоять баком рядом с колонкой (2 клетки).
Tool("refuel", { params = { "vehicle_id" }, fn = function(a, ctx, p)
    local v, err = pickVehicle(a, p)
    if not v then return "error", err end
    local before, gt = gasPercent(v)
    if not gt then return "error", "this vehicle has no gas tank" end
    local pump = ISVehiclePartMenu.getNearbyFuelPump(v)
    if not pump then
        local any, d = nearestPump(v:getX(), v:getY(), v:getZ(), 15)
        if any then return "error", "the gas tank is not next to the pump: park with the tank side within 2 tiles of the pump (" .. U.round(d, 0) .. " tiles now)" end
        return "error", "no working gas pump near the vehicle (no power or the station is empty)"
    end
    ISVehiclePartMenu.onPumpGasoline(p, gt)
    return L.actionJob(ctx, "refuel", function(job, pl)
        local after = gasPercent(v)
        if after and before and after > before then return "done", "refueled " .. before .. "% -> " .. after .. "%", { fuel_before = before, fuel_after = after } end
        return "failed", "fuel did not change (path to the tank failed?)"
    end, "refueling", T("UI_PZBridge_StepRefuel"))
end })

-- Налить бензин из колонки в канистру или пустые бутылки инвентаря.
Tool("take_fuel", { params = { "item_id" }, fn = function(a, ctx, p)
    local pump = nearestPump(p:getX(), p:getY(), p:getZ(), num(a.radius) or 10)
    if not pump then return "error", "no working gas pump nearby (no power or the station is empty)" end
    local list = {}
    local function storeFuel(it)
        local fc = U.try(it, "getFluidContainer")
        if not fc then return false end
        if fc:isEmpty() and not U.try(fc, "isInputLocked") then return true end
        return Fluid and fc:contains(Fluid.Petrol) and fc:getAmount() < fc:getCapacity() and not U.try(it, "isBroken")
    end
    for _, it in ipairs(P.inventoryItems(p)) do
        if (a.item_id and it:getID() == num(a.item_id)) or (not a.item_id and storeFuel(it)) then
            -- без item_id: только канистры и пустые бутылки, не кружки и не кастрюли
            local ft = tostring(it:getFullType())
            local isCan = string.find(ft, "Petrol", 1, true) or string.find(ft, "Gas", 1, true) or string.find(ft, "Jerry", 1, true)
            if a.item_id or isCan or a.bottles == true then list[#list + 1] = it end
        end
    end
    if #list == 0 then return "error", "no empty gas can (or bottles=true for empty bottles, or item_id)" end
    ISWorldObjectContextMenu.onTakeFuelNew(nil, pump, list, nil, p:getPlayerNum())
    local names = U.array({})
    for _, it in ipairs(list) do names[#names + 1] = tostring(it:getDisplayName()) end
    return L.actionJob(ctx, "take_fuel", function(job, pl)
        return "done", "filled " .. #names .. " containers with petrol", { items = names }
    end, "taking fuel", T("UI_PZBridge_StepRefuel"))
end })

-- Разбить окно машины (громко!): так попадают в запертую машину без ключа -
-- потом enter_vehicle и unlock_vehicle изнутри.
Tool("smash_vehicle_window", { params = { "vehicle_id" }, fn = function(a, ctx, p)
    local v, err = pickVehicle(a, p)
    if not v then return "error", err end
    local zs = P.zombies(p, 20, false)
    if #zs > 0 and a.noisy_ok ~= true then
        return "error", "smashing glass is loud and " .. #zs .. " zombies are within 20 tiles (noisy_ok=true to do it anyway)"
    end
    local best, bestD
    for i = 0, (U.try(v, "getPartCount") or 0) - 1 do
        local part = v:getPartByIndex(i)
        local w = part and U.try(part, "getWindow")
        if w and U.try(w, "isHittable") == true and U.try(w, "isDestroyed") ~= true then
            local id = tostring(part:getId())
            -- окно двери, а не лобовое: через него можно сесть и открыть двери
            if string.find(id, "Window", 1, true) and not string.find(id, "Windshield", 1, true) then
                local c = U.try(v, "getAreaCenter", part:getArea())
                local d = c and U.dist(c:getX(), c:getY(), p:getX(), p:getY()) or 99
                if not bestD or d < bestD then best, bestD = part, d end
            end
        end
    end
    if not best then return "error", "no side window to smash (already broken or none)" end
    ISVehiclePartMenu.onSmashWindow(p, best)
    local pid = tostring(best:getId())
    return L.actionJob(ctx, "smash_vehicle_window", function(job, pl)
        local w = best:getWindow()
        if w and U.try(w, "isDestroyed") == true then
            return "done", "smashed " .. pid .. ": now enter_vehicle and unlock_vehicle from inside", V.info(v, pl)
        end
        return "failed", "window not broken"
    end, "smashing the window " .. pid, T("UI_PZBridge_StepSmash"))
end })

Tool("lock_vehicle", { params = { "vehicle_id" }, fn = lockVehicle(true) })
Tool("unlock_vehicle", { params = { "vehicle_id" }, fn = lockVehicle(false) })

---------------------------------------------------------------------------
-- Пересесть: ISSwitchVehicleSeat (ISVehicleMenu.onSwitchSeat). Не соседнее
-- сиденье - через свободное промежуточное, как ISVehicleMenu при посадке.
---------------------------------------------------------------------------

Tool("switch_seat", { params = { "seat" }, fn = function(a, ctx, p)
    local v = p:getVehicle()
    if not v then return "error", "not in a vehicle" end
    local to = num(a.seat)
    if not to then return "error", "seat required (0 = driver, 1 = front passenger, 2.. = back)" end
    local from = v:getSeat(p)
    if to == from then return "ok", "already in seat " .. to end
    local n = U.try(v, "getMaxPassengers") or 0
    if to < 0 or to >= n then return "error", "this vehicle has seats 0.." .. (n - 1) end
    if U.try(v, "isSeatInstalled", to) == false then return "error", "seat " .. to .. " is removed" end
    if U.try(v, "isSeatOccupied", to) == true then return "error", "seat " .. to .. " is occupied" end
    if from == 0 then V.stopDrive("switch_seat") end
    if U.try(v, "canSwitchSeat", from, to) == true then
        ISVehicleMenu.onSwitchSeat(p, to)
    else
        local mid
        for s = 0, n - 1 do
            if s ~= from and s ~= to and U.try(v, "isSeatInstalled", s) ~= false and U.try(v, "isSeatOccupied", s) ~= true
                and U.try(v, "canSwitchSeat", from, s) == true and U.try(v, "canSwitchSeat", s, to) == true then
                mid = s
                break
            end
        end
        if not mid then return "error", "cannot move from seat " .. from .. " to " .. to .. " inside: exit_vehicle and enter_vehicle with seat=" .. to end
        ISVehicleMenu.onSwitchSeat(p, mid)
        ISTimedActionQueue.add(ISSwitchVehicleSeat:new(p, to, mid))
    end
    return L.actionJob(ctx, "switch_seat", function(job, pl)
        local now = pl:getVehicle() and pl:getVehicle():getSeat(pl)
        if now == to then return "done", "now in seat " .. to, V.info(v, pl) end
        return "failed", "still in seat " .. tostring(now)
    end, "changing seats", T("UI_PZBridge_StepSwitchSeat"))
end })

---------------------------------------------------------------------------
-- Сигнализация машины. BaseVehicle:isAlarmActive() - сигнализация воет
-- (есть сигнализация, она сработала, аккумулятор живой); звук слышен далеко,
-- на него идут зомби. Рефлекс (только когда действует агент): событие
-- vehicle_alarm; сидит за рулём своей заведённой машины - уехать на 60 клеток
-- от воющей, иначе убежать на 50 клеток.
---------------------------------------------------------------------------

local alarmState = {}

local function awayPoint(px, py, fx, fy, dist, fvx, fvy)
    local dx, dy = px - fx, py - fy
    local l = math.sqrt(dx * dx + dy * dy)
    if l < 3 then
        dx, dy, l = fvx or 1, fvy or 0, 1
        local l2 = math.sqrt(dx * dx + dy * dy)
        if l2 > 1e-6 then l = l2 end
    end
    return px + dx / l * dist, py + dy / l * dist
end

local function escapeAlarm(p, v, d)
    local vx, vy = v:getX(), v:getY()
    local mine = p:getVehicle()
    if S.job then PZBridge.stopJob("vehicle alarm", "interrupted") end
    if isGamePaused() then PZBridge.setPause(false) end
    if mine and mine:isDriver(p) and mine:isEngineRunning() then
        local fx, fy = forward(mine)
        local tx, ty = awayPoint(mine:getX(), mine:getY(), vx, vy, 60, fx, fy)
        local st = PZBridge.tools.drive_to.fn({ x = tx, y = ty, max_kmh = 30 }, { id = nil, tool = "drive_to" }, p)
        if st == "running" then return "drive" end
    end
    if mine then
        -- в машине, но не уехать: выйти и бежать
        V.stopDrive("vehicle alarm")
        ISVehicleMenu.onExit(p)
        local job = { name = "flee", step = "getting out to flee", stepUI = T("UI_PZBridge_StepFlee") }
        job.update = function(job, player, now)
            if player:getVehicle() then
                if now - job.startedMs > 8000 then return "failed", "could not get out of the vehicle" end
                return nil
            end
            L.startFlee({ id = nil, tool = "flee" }, player, { distance = 50, mode = "run", x = vx, y = vy })
            return nil
        end
        PZBridge.startJob(job, { id = nil, tool = "flee" })
        return "exit_flee"
    end
    L.startFlee({ id = nil, tool = "flee" }, p, { distance = 50, mode = "run", x = vx, y = vy })
    return "flee"
end

function V.alarmWatch(p, now)
    local px, py = p:getX(), p:getY()
    local seen = {}
    for _, v in ipairs(cellVehicles()) do
        local id = U.try(v, "getSqlId") or U.try(v, "getId")
        if id then
            seen[id] = true
            local d = U.dist(v:getX(), v:getY(), px, py)
            local on = (U.try(v, "isAlarmActive") == true) or (U.try(v, "isAlarmSoundOn") == true)
            local was = alarmState[id]
            alarmState[id] = on
            if on and was ~= true and d <= 30 then
                local how = escapeAlarm(p, v, d)
                PZBridge.event("vehicle_alarm", { vehicle = id, name = tostring(U.try(v, "getScriptName") or "?"),
                    x = math.floor(v:getX()), y = math.floor(v:getY()), dist = U.round(d, 1), reaction = how },
                    "car alarm went off nearby: zombies will come to the noise; " .. (how == "drive" and "driving away" or "leaving on foot"))
                PZBridge.notify(T("UI_PZBridge_VehicleAlarm"), true)
            end
        end
    end
    for id in pairs(alarmState) do
        if not seen[id] then alarmState[id] = nil end
    end
end

return V
