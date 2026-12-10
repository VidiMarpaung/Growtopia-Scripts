-- VERSION: GITHUB UPDATE TEST 001
--------------------------------------------------
-- AUTO COPY SONG v3.5 - GROWLAUNCHER MODULE
-- Fix: bot tidak bergerak / tidak place saat paste.
--  * Hapus setPos/SetPosition/PlaceTile (tidak ada di API GrowLauncher)
--  * Gerak pakai FindPath(tileX, tileY)  -> koordinat TILE, bukan pixel
--  * Place pakai sendPacketRaw(false, {type=3, value=id, x, y, px, py})
--  * Bot hanya pindah kalau target di luar jangkauan (lebih cepat, anti-stuck)
--------------------------------------------------

local CATEGORY = "Auto Copy Song"
local ICON = "MusicNote"
local MAX_ISSUES_SHOWN = 20

local function log_(text)
    LogToConsole("`c[`9AutoCopySong``] `0" .. tostring(text))
end

local function notify(text)
    pcall(sendNotification, text)
end

local getTileFn = getTile or GetTile
local getInventoryFn = getInventory or GetInventory
local sleepFn = sleep or Sleep
local findPathFn = FindPath or findPath

local function runSafe(label, fn)
    local ok, err = pcall(fn)
    if not ok then
        log_("`4ERROR in " .. label .. ": " .. tostring(err) .. "``")
    end
end

--------------------------------------------------
-- DATABASE ITEM MUSIK
--------------------------------------------------
local MUSIC_DATABASE = {
    [412] = "Sheet Music: Blank",
    [420] = "Sheet Music: Piano Note",
    [422] = "Sheet Music: Sharp Piano",
    [424] = "Sheet Music: Flat Piano",
    [414] = "Sheet Music: Bass Note",
    [416] = "Sheet Music: Sharp Bass",
    [418] = "Sheet Music: Flat Bass",
    [426] = "Sheet Music: Drums",
    [4634] = "Sheet Music: Sax Note",
    [4636] = "Sheet Music: Sharp Sax",
    [4638] = "Sheet Music: Flat Sax",
    [4640] = "Sheet Music: Repeat Begin",
    [4642] = "Sheet Music: Repeat End",
    [6032] = "Sheet Music: Sharp Spanish Guitar",
    [6034] = "Sheet Music: Flat Spanish Guitar",
    [5728] = "Sheet Music: Sharp Flute",
    [5730] = "Sheet Music: Flat Flute",
    [6812] = "Sheet Music: Flat Violin",
    [6810] = "Sheet Music: Sharp Violin",
    [7222] = "Sheet Music: Flat Lyre",
    [7220] = "Sheet Music: Sharp Lyre",
    [10532] = "Sheet Music: Flat Electric Guitar",
    [10530] = "Sheet Music: Sharp Electric Guitar",
    [10832] = "Sheet Music: Flat Mexican Trumpet",
    [10830] = "Sheet Music: Sharp Mexican Trumpet",
    [4192] = "Sheet Music: Spooky",
    [5726] = "Sheet Music: Flute Note",
    [5370] = "Sheet Music: Winterfest",
    [10528] = "Sheet Music: Electric Guitar",
    [6030] = "Sheet Music: Spanish Guitar Note",
    [6808] = "Sheet Music: Violin Note",
    [7218] = "Sheet Music: Lyre Note",
    [10828] = "Sheet Music: Mexican Trumpet",
    [4630] = "Audio Gear",
    [4632] = "Audio Rack"
}

local function isAudioItem(id)
    return id == 4630 or id == 4632
end

local function itemName(id)
    return MUSIC_DATABASE[id] or ("ID:" .. tostring(id))
end

local function sortedIds(t)
    local ids = {}
    for id in pairs(t) do ids[#ids + 1] = id end
    table.sort(ids)
    return ids
end

--------------------------------------------------
-- STATE & SETTING
--------------------------------------------------
local blueprint = { isReady = false, tiles = {} }
local pasteDelay = 200
local isPasting = false
local autoModFly = true
local clusterMode = true        -- kelompokkan banyak blok per 1 titik berdiri (lebih cepat)

local reach = 3            -- jarak maksimal (tile) dari bot ke blok yang di-place
local MOVE_TIMEOUT = 3000  -- ms menunggu FindPath sampai bot tiba
local MAX_MOVE_TRIES = 6   -- jumlah titik berdiri alternatif yang dicoba
local PLACE_RETRY = 2      -- berapa kali kirim ulang jika blok belum muncul
local WORLD_W, WORLD_H = 100, 60

--------------------------------------------------
-- MODFLY
--------------------------------------------------
local function ensureModFly()
    if not autoModFly then return end
    local ok, current = pcall(getValue, 0, "ModFly")
    if ok and current == true then return end

    local ok2, err = pcall(editToggle, "ModFly", true)
    if ok2 then
        log_("`2ModFly aktif secara otomatis.``")
    else
        log_("`4Gagal mengaktifkan ModFly: " .. tostring(err) .. "``")
    end
end

--------------------------------------------------
-- HELPER POSISI & GERAK (SEMUA DALAM KOORDINAT TILE)
--------------------------------------------------
local function playerTile()
    local p = getLocal()
    return math.floor(p.posX / 32), math.floor(p.posY / 32)
end

local function inReach(tx, ty)
    local px, py = playerTile()
    local dx, dy = tx - px, ty - py
    return (dx * dx + dy * dy) <= (reach * reach)
end

local function isSolid(x, y)
    if x < 0 or y < 0 or x >= WORLD_W or y >= WORLD_H then return true end
    local t = getTileFn(x, y)
    if not t then return true end
    return (t.fg or 0) ~= 0 and t.collidable == true
end

-- Jangan berdiri di Lava (4) atau Main Door (6)
local function isHazard(x, y)
    local t = getTileFn(x, y)
    return t ~= nil and (t.fg == 4 or t.fg == 6)
end

local function canStand(x, y)
    return not isSolid(x, y) and not isHazard(x, y)
end

local function waitFor(cond, timeoutMs, step)
    step = step or 25
    local waited = 0
    while waited < timeoutMs do
        if cond() then return true end
        sleepFn(step)
        waited = waited + step
    end
    return cond()
end

-- Pindah langsung ke tile (tx,ty). Return true bila bot benar-benar tiba.
local function moveExact(tx, ty)
    local px, py = playerTile()
    if px == tx and py == ty then return true end
    if type(findPathFn) ~= "function" then
        log_("`4Fungsi FindPath tidak ditemukan di launcher ini!``")
        return false
    end
    local ok, err = pcall(findPathFn, tx, ty)
    if not ok then
        log_("`4FindPath error: " .. tostring(err) .. "``")
        return false
    end
    local arrived = waitFor(function()
        local x, y = playerTile()
        return x == tx and y == ty
    end, MOVE_TIMEOUT, 50)
    if arrived then sleepFn(40) end
    return arrived
end

-- Place 1 blok lewat raw packet (type 3 = tile change). px,py = TILE target.
local function placeAt(tx, ty, id)
    local p = getLocal()
    sendPacketRaw(false, {
        type = 3,
        value = id,
        x = p.posX,
        y = p.posY,
        px = tx,
        py = ty
    })
end

--------------------------------------------------
-- LANGKAH 1: SCAN & COPY WORLD
--------------------------------------------------
local function scanWorld()
    log_("Memindai world sumber...")
    local tiles, counts = {}, {}

    local function addLayer(tile, x, y, layer)
        local id = tile[layer]
        if id and id ~= 0 and MUSIC_DATABASE[id] then
            local audio = isAudioItem(id)
            tiles[#tiles + 1] = {
                x = x, y = y, layer = layer, id = id,
                notes = audio and tile.extra and tile.extra.label or nil,
                volume = audio and tile.extra and tile.extra.volume or nil
            }
            counts[id] = (counts[id] or 0) + 1
        end
    end

    local width, height = 100, 60
    pcall(function()
        local size = getWorldTileMap().size
        if size and size.x and size.y then width, height = size.x, size.y end
    end)
    WORLD_W, WORLD_H = width, height
    log_("Ukuran world terdeteksi: " .. width .. " x " .. height)

    for y = 0, height - 1 do
        for x = 0, width - 1 do
            local tile = getTileFn(x, y)
            if tile then
                addLayer(tile, x, y, "fg")
                addLayer(tile, x, y, "bg")
            end
        end
    end

    if #tiles == 0 then
        log_("`4[Gagal] Tidak ada blok musik ditemukan di world ini!``")
        notify("Scan gagal: 0 blok musik")
        return
    end

    blueprint = { isReady = true, tiles = tiles }

    log_("`2[Selesai] Berhasil menyalin " .. #tiles .. " blok musik:``")
    for _, id in ipairs(sortedIds(counts)) do
        log_("  " .. itemName(id) .. " x" .. counts[id])
    end
    notify("Berhasil menyalin " .. #tiles .. " blok musik")
end

--------------------------------------------------
-- HELPER VALIDASI (BLOK KOSONG / AUDIO RACK BEDA ISI)
--------------------------------------------------
local function expectedIdOf(t)
    if t.id == 4630 then return 4632 end -- Audio Gear -> Audio Rack
    return t.id
end

-- true bila note/volume Audio Rack di world TIDAK sama dengan blueprint
local function rackMismatch(t, tile)
    if not isAudioItem(t.id) then return false end
    local extra = tile and tile.extra
    if tostring(extra and extra.label or "") ~= tostring(t.notes or "") then
        return true
    end
    if t.volume and tonumber(extra and extra.volume) ~= tonumber(t.volume) then
        return true
    end
    return false
end

--------------------------------------------------
-- BLOK YANG PERLU DIKERJAKAN (PENDING), URUT SNAKE PER BARIS
-- = blok yang belum terpasang  +  Audio Rack yang isinya beda
--------------------------------------------------
local function getPending()
    local pending = {}
    for _, t in ipairs(blueprint.tiles) do
        local tile = getTileFn(t.x, t.y)
        local current = tile and tile[t.layer] or 0
        if current == 0 then
            pending[#pending + 1] = t
        elseif current == expectedIdOf(t) and rackMismatch(t, tile) then
            pending[#pending + 1] = t
        end
    end

    table.sort(pending, function(a, b)
        if a.y ~= b.y then return a.y < b.y end
        if a.y % 2 == 0 then return a.x < b.x end
        return a.x > b.x
    end)
    return pending
end

--------------------------------------------------
-- LANGKAH 2: CEK MATERIAL
--------------------------------------------------
local function checkMaterials()
    if not blueprint.isReady then
        log_("`4Blueprint belum ada. Silakan klik '1. Scan & Copy World' terlebih dahulu!``")
        notify("Blueprint kosong")
        return
    end

    local needed = {}
    for _, t in ipairs(blueprint.tiles) do
        local targetId = t.id
        if targetId == 4630 then targetId = 4632 end
        needed[targetId] = (needed[targetId] or 0) + 1
    end

    local owned = {}
    local inventory = getInventoryFn()
    if type(inventory) == "table" then
        for _, item in pairs(inventory) do
            if type(item) == "table" then
                local id = tonumber(item.id or item.itemid or item.itemID)
                local count = tonumber(item.amount or item.count or item.itemCount)
                if id and id > 0 then
                    owned[id] = (owned[id] or 0) + (count or 0)
                end
            end
        end
    end

    log_("`2=== CEK MATERIAL INVENTORY (TAS ANDA) ===``")
    for _, id in ipairs(sortedIds(needed)) do
        local have = owned[id] or 0
        local req = needed[id]
        if have >= req then
            log_("`2[CUKUP] " .. itemName(id) .. ": " .. have .. "/" .. req .. "``")
        else
            log_("`e[KURANG/SEBAGIAN] " .. itemName(id) .. ": " .. have .. "/" .. req .. " (Bisa dicicil)``")
        end
    end

    local pending = getPending()
    log_("Sisa blok belum terpasang di world tujuan: " .. #pending .. " dari total " .. #blueprint.tiles .. " blok.")
end

--------------------------------------------------
-- VERIFIKASI HASIL PASTE
--------------------------------------------------
local function verifyPaste()
    if not blueprint.isReady then
        log_("`4Blueprint kosong. Tidak ada yang bisa diverifikasi.``")
        return
    end

    local good, missing, wrong, badAudio = 0, 0, 0, 0
    local issues = {}

    for _, t in ipairs(blueprint.tiles) do
        local tile = getTileFn(t.x, t.y)
        local current = tile and tile[t.layer] or 0

        local expectedId = t.id
        if expectedId == 4630 then expectedId = 4632 end

        local where = "(" .. t.x .. "," .. t.y .. ") " .. itemName(expectedId)

        if current == 0 then
            missing = missing + 1
            issues[#issues + 1] = where .. " - belum terpasang"
        elseif current ~= expectedId then
            wrong = wrong + 1
            issues[#issues + 1] = where .. " - posisi terisi item lain (ID " .. current .. ")"
        else
            local audioMismatch = rackMismatch(t, tile)
            if audioMismatch then
                badAudio = badAudio + 1
                issues[#issues + 1] = where .. " - setting audio berbeda"
            else
                good = good + 1
            end
        end
    end

    local total = #blueprint.tiles
    if #issues == 0 then
        log_("`2[Verifikasi] Sempurna! Semua " .. total .. " blok cocok.``")
        notify("Verifikasi: Semua cocok!")
        return
    end

    log_("`4[Verifikasi] " .. good .. "/" .. total .. " cocok | Belum dipasang: " .. missing
        .. " | Salah item: " .. wrong .. " | Audio beda: " .. badAudio .. "``")
    for i = 1, math.min(#issues, MAX_ISSUES_SHOWN) do
        log_("  " .. issues[i])
    end
    if #issues > MAX_ISSUES_SHOWN then
        log_("  ... dan " .. (#issues - MAX_ISSUES_SHOWN) .. " masalah lainnya")
    end
    notify("Verifikasi menemukan masalah")
end

--------------------------------------------------
-- LANGKAH 3: PASTE / SYNC SONG
--------------------------------------------------
local function tileHas(t, id)
    local tile = getTileFn(t.x, t.y)
    return tile ~= nil and tile[t.layer] == id
end

-- Kirim setting 1 Audio Rack (wrench -> dialog_return). Bot harus dalam jangkauan.
local function sendRackSettings(t)
    placeAt(t.x, t.y, 32) -- wrench supaya server tahu tile yang diedit
    sleepFn(math.max(pasteDelay, 150))
    local packet = string.format(
        "action|dialog_return\ndialog_name|supermusic\ntilex|%d|\ntiley|%d|\nvolume|%d\ntext|%s\n",
        t.x, t.y, math.floor(tonumber(t.volume) or 100), t.notes or "")
    pcall(sendPacket, 2, packet)
end

-- Sinkronkan banyak rack sekaligus (tanpa jalan satu per satu).
-- Return: daftar rack yang MASIH belum cocok setelah 3 putaran.
local function syncRacks(list)
    local todo = list
    for round = 1, 3 do
        for _, t in ipairs(todo) do
            if not isPasting then return todo end
            sendRackSettings(t)
        end
        sleepFn(350)
        local nxt = {}
        for _, t in ipairs(todo) do
            if rackMismatch(t, getTileFn(t.x, t.y)) then nxt[#nxt + 1] = t end
        end
        todo = nxt
        if #todo == 0 then return {} end
    end
    return todo
end

-- Titik berdiri alternatif untuk 1 target: x-1, x+1, tile target sendiri (0,0), lalu di atasnya
local function soloStands(tx, ty)
    local offs = { {-1,0}, {1,0}, {0,0}, {0,-1}, {-1,-1}, {1,-1}, {-2,0}, {2,0}, {0,-2} }
    local px, py = playerTile()
    local first, rest = {}, {}
    for _, o in ipairs(offs) do
        local cx, cy = tx + o[1], ty + o[2]
        if canStand(cx, cy) then
            local item = { x = cx, y = cy }
            if cx == px and cy == py then first[#first + 1] = item else rest[#rest + 1] = item end
        end
    end
    for _, item in ipairs(rest) do first[#first + 1] = item end
    return first
end

-- Kerjakan 1 target sendirian dengan mencoba beberapa titik berdiri.
-- Return: status, alasan
local function soloTile(t)
    local placeId = expectedIdOf(t)
    local tile0 = getTileFn(t.x, t.y)
    local current0 = tile0 and tile0[t.layer] or 0
    local needPlace = (current0 == 0)

    local stands = soloStands(t.x, t.y)
    if #stands == 0 then
        return "unreachable", "tidak ada titik berdiri kosong di sekitar blok"
    end

    local why = "gagal place"
    for _, st in ipairs(stands) do
        if not isPasting then return "skipped", "dihentikan" end
        if moveExact(st.x, st.y) then
            local tile = getTileFn(t.x, t.y)
            local current = tile and tile[t.layer] or 0
            if current == 0 then
                placeAt(t.x, t.y, placeId)
                if waitFor(function() return tileHas(t, placeId) end, math.max(pasteDelay, 250) + 250, 25) then
                    current = placeId
                else
                    why = "game menolak place dari (" .. st.x .. "," .. st.y .. ")"
                end
            end
            if current == placeId then
                if isAudioItem(placeId) and rackMismatch(t, getTileFn(t.x, t.y)) then
                    if #syncRacks({ t }) > 0 then
                        return "rackfail", "note/volume belum cocok setelah 3x coba"
                    end
                    return (needPlace and "placed" or "updated"), ""
                end
                return (needPlace and "placed" or "skipped"), ""
            end
        else
            why = "FindPath ke (" .. st.x .. "," .. st.y .. ") gagal/timeout"
        end
    end

    local tile = getTileFn(t.x, t.y)
    return "failed", why .. " | ID di posisi itu sekarang: " .. tostring(tile and tile[t.layer])
end

-- Susun titik berdiri: tiap titik melayani SEBANYAK MUNGKIN target dalam jangkauan.
-- pending sudah terurut per baris (y), jadi pencarian dibatasi pada baris sekitar.
local function buildStops(pending)
    local n = #pending
    local used = {}
    local stops = {}
    local lastX, lastY = playerTile()
    local R2 = reach * reach

    for i = 1, n do
        if not used[i] then
            local a = pending[i]
            local best, bestCover, bestScore
            for dy = -reach, reach do
                for dx = -reach, reach do
                    if dx * dx + dy * dy <= R2 then
                        local cx, cy = a.x + dx, a.y + dy
                        if canStand(cx, cy) and not (cx == a.x and cy == a.y) then
                            local cover = {}
                            for j = i, n do
                                if not used[j] then
                                    local t = pending[j]
                                    if t.y - cy > reach then break end
                                    local ddx, ddy = t.x - cx, t.y - cy
                                    if ddx * ddx + ddy * ddy <= R2 and not (t.x == cx and t.y == cy) then
                                        cover[#cover + 1] = j
                                    end
                                end
                            end
                            local score = #cover * 100 - (math.abs(cx - lastX) + math.abs(cy - lastY))
                            if not best or score > bestScore then
                                best, bestCover, bestScore = { x = cx, y = cy }, cover, score
                            end
                        end
                    end
                end
            end

            local stop = { targets = {} }
            if best then
                stop.x, stop.y = best.x, best.y
                for _, j in ipairs(bestCover) do
                    used[j] = true
                    stop.targets[#stop.targets + 1] = pending[j]
                end
                lastX, lastY = best.x, best.y
            else
                used[i] = true
                stop.targets[1] = a
            end
            stops[#stops + 1] = stop
        end
    end
    return stops
end

local function addResult(stats, failedList, t, res, why)
    local where = "(" .. t.x .. "," .. t.y .. ") " .. itemName(expectedIdOf(t))
    if res == "placed" then stats.placed = stats.placed + 1
    elseif res == "updated" then stats.updated = stats.updated + 1
    elseif res == "unreachable" then
        stats.unreachable = stats.unreachable + 1
        failedList[#failedList + 1] = where .. " - " .. tostring(why)
    elseif res == "failed" then
        stats.failed = stats.failed + 1
        failedList[#failedList + 1] = where .. " - " .. tostring(why)
    elseif res == "rackfail" then
        stats.rackfail = stats.rackfail + 1
        failedList[#failedList + 1] = where .. " - " .. tostring(why)
    end
end

-- Kerjakan 1 titik berdiri: place semua target -> verifikasi -> set semua rack -> sisanya solo
local function processStop(stop, stats, failedList)
    local standOk = false
    if stop.x and canStand(stop.x, stop.y) then
        standOk = moveExact(stop.x, stop.y)
    end
    local px, py = playerTile()

    local solo, placedNow, rackNow = {}, {}, {}
    for _, t in ipairs(stop.targets) do
        if not isPasting then return end
        local tile = getTileFn(t.x, t.y)
        local current = tile and tile[t.layer] or 0
        local placeId = expectedIdOf(t)
        local reachable = standOk and inReach(t.x, t.y)

        if current == 0 then
            if reachable and not (px == t.x and py == t.y) then
                placeAt(t.x, t.y, placeId)
                sleepFn(pasteDelay)
                placedNow[#placedNow + 1] = t
            else
                solo[#solo + 1] = t
            end
        elseif current == placeId and rackMismatch(t, tile) then
            if reachable then rackNow[#rackNow + 1] = t else solo[#solo + 1] = t end
        end
    end

    -- Verifikasi hasil place sekaligus
    local rackNew = {}
    if #placedNow > 0 then
        waitFor(function()
            for _, t in ipairs(placedNow) do
                if not tileHas(t, expectedIdOf(t)) then return false end
            end
            return true
        end, 500, 25)
        for _, t in ipairs(placedNow) do
            local id = expectedIdOf(t)
            if tileHas(t, id) then
                if isAudioItem(id) and rackMismatch(t, getTileFn(t.x, t.y)) then
                    rackNew[#rackNew + 1] = t
                else
                    stats.placed = stats.placed + 1
                end
            else
                solo[#solo + 1] = t
            end
        end
    end

    -- Set note & volume semua rack di titik ini sekaligus
    local rackAll = {}
    for _, t in ipairs(rackNew) do rackAll[#rackAll + 1] = t end
    for _, t in ipairs(rackNow) do rackAll[#rackAll + 1] = t end
    if #rackAll > 0 then
        local bad = syncRacks(rackAll)
        local badSet = {}
        for _, t in ipairs(bad) do badSet[t] = true end
        for _, t in ipairs(rackNew) do
            addResult(stats, failedList, t, badSet[t] and "rackfail" or "placed", "note/volume belum cocok setelah 3x coba")
        end
        for _, t in ipairs(rackNow) do
            addResult(stats, failedList, t, badSet[t] and "rackfail" or "updated", "note/volume belum cocok setelah 3x coba")
        end
    end

    -- Sisa yang gagal / di luar jangkauan: coba titik berdiri alternatif satu per satu
    for _, t in ipairs(solo) do
        if not isPasting then return end
        local res, why = soloTile(t)
        addResult(stats, failedList, t, res, why)
    end
end

-- Cek seluruh world (data client, tanpa berjalan sama sekali)
local function summarizeWorld()
    local missing, rackBad, blocked = 0, 0, {}
    for _, t in ipairs(blueprint.tiles) do
        local tile = getTileFn(t.x, t.y)
        local current = tile and tile[t.layer] or 0
        local expected = expectedIdOf(t)
        if current == 0 then
            missing = missing + 1
        elseif current == expected then
            if rackMismatch(t, tile) then rackBad = rackBad + 1 end
        else
            blocked[#blocked + 1] = "(" .. t.x .. "," .. t.y .. ") terisi ID " .. current
                .. ", seharusnya " .. itemName(expected)
        end
    end
    return missing, rackBad, blocked
end

local function pasteWorker(pending)
    local stats = { placed = 0, updated = 0, unreachable = 0, failed = 0, rackfail = 0 }
    local failedList = {}

    local stops
    if clusterMode then
        stops = buildStops(pending)
    else
        stops = {}
        for _, t in ipairs(pending) do stops[#stops + 1] = { targets = { t } } end
    end
    log_("Rencana: " .. #stops .. " titik berdiri untuk " .. #pending .. " target.")

    local ok, err = pcall(function()
        for i, stop in ipairs(stops) do
            if not isPasting then break end
            processStop(stop, stats, failedList)
            if i % 10 == 0 then
                log_("Progress: " .. i .. "/" .. #stops .. " titik")
            end
        end
    end)

    local wasStopped = not isPasting
    isPasting = false

    if ok then
        log_("`2[Sync " .. (wasStopped and "Dihentikan" or "Selesai") .. "] Terpasang baru: " .. stats.placed
            .. " | Rack diperbarui: " .. stats.updated
            .. " | Tidak terjangkau: " .. stats.unreachable
            .. " | Gagal place: " .. stats.failed
            .. " | Rack gagal: " .. stats.rackfail .. "``")
        for i = 1, math.min(#failedList, 10) do
            log_("  " .. failedList[i])
        end
        notify("Sync selesai: " .. stats.placed .. " baru, " .. stats.updated .. " diperbarui")
    else
        log_("`4[Sync Berhenti] Terjadi error: " .. tostring(err) .. "``")
    end

    sleepFn(500)
    runSafe("verifikasi", verifyPaste)
end

local function pasteSong()
    if isPasting then
        log_("`4Proses paste sedang berjalan. Harap tunggu hingga selesai.``")
        return
    end
    if not blueprint.isReady then
        log_("`4Blueprint belum ada. Lakukan '1. Scan & Copy World' dahulu!``")
        notify("Gagal paste: blueprint kosong")
        return
    end

    local missing, rackBad, blocked = summarizeWorld()
    log_("`9[Cek World]`` Belum terpasang: " .. missing .. " | Rack beda isi: " .. rackBad
        .. " | Posisi terisi item lain: " .. #blocked)
    for i = 1, math.min(#blocked, 10) do
        log_("  `e" .. blocked[i] .. "``")
    end
    if #blocked > 0 then
        log_("`eBlok yang terisi item lain TIDAK ditimpa bot. Hancurkan manual blok penghalang itu, lalu jalankan Sync lagi.``")
    end

    local pending = getPending()
    if #pending == 0 then
        log_("Tidak ada yang perlu dikerjakan. Menjalankan verifikasi...")
        verifyPaste()
        return
    end

    ensureModFly()
    isPasting = true
    log_("`2[Paste Dimulai] " .. #pending .. " blok/rack akan dipasang atau diperbarui...``")
    notify("Memulai paste...")

    if type(runCoroutine) == "function" then
        runCoroutine(function() pasteWorker(pending) end)
    else
        coroutine.wrap(function() pasteWorker(pending) end)()
    end
end

local function stopPaste()
    if isPasting then
        isPasting = false
        log_("`eMenghentikan paste...``")
    else
        log_("Tidak ada proses paste yang berjalan.")
    end
end

--------------------------------------------------
-- DEBUG: REKAM PAKET & DUMP DATA AUDIO RACK
--------------------------------------------------
local logPackets = false

local function showable(str)
    return (tostring(str):gsub("\n", "\\n"))
end

local function dumpTable(prefix, t, depth)
    if type(t) ~= "table" or depth > 2 then return end
    for k, v in pairs(t) do
        if type(v) == "table" then
            log_(prefix .. tostring(k) .. " = {")
            dumpTable(prefix .. "  ", v, depth + 1)
        else
            log_(prefix .. tostring(k) .. " = " .. showable(v))
        end
    end
end

-- Dump isi tile.extra pada posisi blok audio pertama di blueprint
local function debugRack()
    local target
    for _, t in ipairs(blueprint.tiles) do
        if isAudioItem(t.id) then target = t break end
    end
    if not target then
        log_("`4Tidak ada Audio Rack di blueprint. Scan world sumber dulu.``")
        return
    end
    local tile = getTileFn(target.x, target.y)
    log_("`9[DEBUG] Tile (" .. target.x .. "," .. target.y .. ") fg=" .. tostring(tile and tile.fg) .. "``")
    if tile and tile.extra then
        dumpTable("  extra.", tile.extra, 0)
    else
        log_("  tile.extra KOSONG")
    end
    log_("  tersimpan di blueprint: notes=" .. showable(target.notes) .. " volume=" .. tostring(target.volume))
end

local function onSendPacketDebug(ptype, pkt)
    if logPackets then
        log_("`e[SEND type=" .. tostring(ptype) .. "]`` " .. showable(pkt))
    end
end

local function onVariantDebug(var, pkt)
    if logPackets and var and var.v1 == "OnDialogRequest" then
        log_("`e[DIALOG]`` " .. showable(var.v2))
    end
end

--------------------------------------------------
-- HANDLER TOMBOL & SLIDER GUI
--------------------------------------------------
function onValue(_, name, value)
    if name == "acs_scan" then
        runSafe("scan", scanWorld)
    elseif name == "acs_check" then
        runSafe("material check", checkMaterials)
    elseif name == "acs_paste" then
        runSafe("paste", pasteSong)
    elseif name == "acs_stop" then
        runSafe("stop", stopPaste)
    elseif name == "acs_verify" then
        runSafe("verify", verifyPaste)
    elseif name == "acs_delay" then
        local v = tonumber(value)
        if v then pasteDelay = v end
    elseif name == "acs_reach" then
        local v = tonumber(value)
        if v then reach = math.max(1, math.floor(v)) end
    elseif name == "acs_modfly" then
        autoModFly = (value == true)
    elseif name == "acs_cluster" then
        clusterMode = (value == true)
    elseif name == "acs_log" then
        logPackets = (value == true)
        log_("Perekam paket " .. (logPackets and "`2AKTIF``" or "`4MATI``"))
    elseif name == "acs_debug" then
        runSafe("debug rack", debugRack)
    end
end

addHook(onValue, "onValue")
addHook(onSendPacketDebug, "onSendPacket")
addHook(onVariantDebug, "onVariant")

--------------------------------------------------
-- DAFTARKAN MODUL KE SIDEBAR LAUNCHER
--------------------------------------------------
local ok, err = pcall(function()
    local ui = UserInterface.new("AutoCopySong", ICON)

    ui:addLabel("Auto Copy Song v3.5")
    ui:addButton("1. Scan & Copy World", "acs_scan")
    ui:addButton("2. Check Material Inventory", "acs_check")
    ui:addButton("3. Paste / Sync Song to World", "acs_paste")
    ui:addButton("Stop Paste", "acs_stop")
    ui:addButton("4. Verify Result", "acs_verify")
    ui:addSlider("Paste Delay (ms)", 50, 1000, 200, 10, false, "acs_delay")
    ui:addSlider("Reach (tiles)", 1, 5, 3, 1, false, "acs_reach")
    ui:addToggle("Auto ModFly saat paste", true, "acs_modfly", false)
    ui:addToggle("Mode cepat (1 titik banyak blok)", true, "acs_cluster", false)
    ui:addToggle("DEBUG: Rekam paket & dialog", false, "acs_log", false)
    ui:addButton("DEBUG: Dump data Audio Rack", "acs_debug")

    addCategory(CATEGORY, ICON)
    addIntoModule(ui:generateJSON(), CATEGORY)
end)

if ok then
    pcall(applyHook)
    log_("`2Modul Auto Copy Song v3.5 berhasil dimuat!``")
    notify("Added Auto Copy Song v3.5")
else
    log_("`4ERROR memuat modul: " .. tostring(err) .. "``")
end
