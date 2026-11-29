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
local function steerFrame()
    local d = drive
    if not d then return end
    local v = d.v
    if not v or isGamePaused() then return end
    local tx, ty = d.tx, d.ty
    local vx, vy = v:getX(), v:getY()
    local dx, dy = tx - vx, ty - vy
    local dist = math.sqrt(dx * dx + dy * dy)
    if dist < 0.5 then return end
    local fx, fy = forward(v)
    if fx == 0 and fy == 0 then return end
    local ux, uy = dx / dist, dy / dist
    local cross = fx * uy - fy * ux
    local dot = fx * ux + fy * uy
    local err = math.atan2(cross, dot)
    d.err = err
    local steer = KP * err
    if steer > STEER_MAX then steer = STEER_MAX elseif steer < -STEER_MAX then steer = -STEER_MAX end
    if math.abs(steer) < 0.02 then return end
    local kmh = math.abs(v:getCurrentSpeedKmHour() or 0)
    if kmh > 60 then kmh = 60 end
    local mass = U.try(v, "getMass") or 1200
    local mult = getGameTime():getMultiplier()
    if mult < 0.1 then mult = 0.1 elseif mult > 3 then mult = 3 end
    local F = math.abs(steer) * STRENGTH * (MASS_K * mass * kmh * kmh + MASS_BASE * mass) * IMPULSE_SCALE * (mult / MULT_NORM)
    local sgn = (steer > 0 and 1 or -1) * d.sign
    -- p: вектор курса, повёрнутый на 90 градусов
    local px, py = -fy, fx
    d.parity = -(d.parity or 1)
    local imp = BaseVehicle.allocVector3f()
    local rel = BaseVehicle.allocVector3f()
    imp:set(sgn * F * px, 0, sgn * F * py)
    rel:set(ARM * fx + d.parity * 0.5 * px, 0, ARM * fy + d.parity * 0.5 * py)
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

-- drive_to: ехать к точке (или по списку точек path=[[x,y],...]) на скорости до max_kmh.
Tool("drive_to", { params = { "x", "y" }, fn = function(a, ctx, p)
    local v = p:getVehicle()
    if not v or not v:isDriver(p) then return "error", "not in the driver seat (enter_vehicle, start_engine first)" end
    if not v:isEngineRunning() then return "error", "engine is off (start_engine)" end
    local pts = {}
    if type(a.path) == "table" then
        for _, pt in ipairs(a.path) do
            if type(pt) == "table" and num(pt[1]) and num(pt[2]) then pts[#pts + 1] = { num(pt[1]), num(pt[2]) } end
        end
    end
    if num(a.x) and num(a.y) then pts[#pts + 1] = { num(a.x), num(a.y) } end
    if #pts == 0 then return "error", "x,y or path required" end
    local maxKmh = math.min(num(a.max_kmh) or 25, 60)
    local arrive = num(a.arrive) or 5
    V.stopDrive("replaced")
    drive = { v = v, pts = pts, i = 1, tx = pts[1][1], ty = pts[1][2], sign = 1, parity = 1,
              calib = { t = U.nowMs(), err = nil, flips = 0 }, slowSince = nil }
    pcall(v.setRegulator, v, true)
    pcall(v.setRegulatorSpeed, v, math.min(10, maxKmh))
    local job = { name = "drive_to", step = "driving", stepUI = T("UI_PZBridge_StepDrive") }
    job.update = function(job, player, now)
        local d = drive
        if not d then return "interrupted", "drive stopped" end
        if player:getVehicle() ~= v then V.stopDrive("left vehicle"); return "failed", "not in the vehicle any more" end
        if not v:isEngineRunning() then V.stopDrive("engine off"); return "failed", "engine stopped (out of fuel?)" end
        local dist = U.dist(v:getX(), v:getY(), d.tx, d.ty)
        local last = d.i >= #d.pts
        if dist <= (last and arrive or math.max(arrive, 6)) then
            if last then
                V.stopDrive("arrived")
                return "done", "arrived at " .. math.floor(d.tx) .. "," .. math.floor(d.ty), V.info(v, player)
            end
            d.i = d.i + 1
            d.tx, d.ty = d.pts[d.i][1], d.pts[d.i][2]
        end
        -- автонастройка знака толчка: если ошибка курса растёт при повороте, знак наоборот
        local err = math.abs(d.err or 0)
        local kmh = math.abs(v:getCurrentSpeedKmHour() or 0)
        if now - d.calib.t > 700 then
            if d.calib.err and err > 0.35 and kmh > 3 and err > d.calib.err + 0.12 and d.calib.flips < 3 then
                d.sign = -d.sign
                d.calib.flips = d.calib.flips + 1
                PZBridge.event("drive_calibrate", { sign = d.sign }, "steering sign flipped")
            end
            d.calib.t, d.calib.err = now, err
        end
        -- скорость: медленно при большой ошибке курса, у цели и перед зомби
        local target = maxKmh
        if err > 0.6 then target = math.min(target, 8) elseif err > 0.3 then target = math.min(target, 15) end
        if dist < 20 then target = math.min(target, 10) end
        local zn, zd = zombiesAhead(v, 14)
        if zn > 0 then
            if zn >= 3 or (zd and zd < 4) then
                target = 0
            else
                target = math.min(target, 6)
            end
        end
        if target <= 0 then
            pcall(v.setRegulator, v, false)
            pcall(v.setForceBrake, v)
        else
            if not v:isRegulator() then pcall(v.setRegulator, v, true) end
            pcall(v.setRegulatorSpeed, v, math.max(5, math.floor(target)))
        end
        -- застряли: скорость почти ноль 5 секунд, а ехать надо
        if kmh < 1.5 and target > 0 then
            d.slowSince = d.slowSince or now
            if now - d.slowSince > 5000 then
                V.stopDrive("stuck")
                return "failed", "stuck (obstacle, ditch or zombies); get out or try another path", V.info(v, player)
            end
        else
            d.slowSince = nil
        end
        job.step = string.format("driving to %d,%d: %.0f m, %.0f km/h, heading error %.0f deg%s",
            math.floor(d.tx), math.floor(d.ty), dist, kmh, err * 57.3, zn > 0 and (", zombies ahead " .. zn) or "")
        job.stepUI = T("UI_PZBridge_StepDrive")
        return nil
    end
    job.stop = function(job, player) V.stopDrive("job stopped") end
    PZBridge.startJob(job, ctx)
    return "running", "driving to " .. math.floor(drive.tx) .. "," .. math.floor(drive.ty)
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
