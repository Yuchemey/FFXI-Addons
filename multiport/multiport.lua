--[[
    Multiport (Lua addon)

    Syncs homepoint teleports across multibox clients.

    Lua rewrite of the Multiport Ashita v4 plugin by Ushikai
    (https://github.com/justinchervony/multiport). The original DLL ships as a
    Debug build that needs Visual Studio's debug runtimes and will not load on
    normal PCs, so this addon reproduces it without any compiling.

    Requirements: Multisend plugin loaded, this addon loaded on every client.

    Usage:
      1. Every character stands next to a homepoint crystal (within 6 yalms) -
         any crystal, anywhere; they do not need to be together.
      2. The main uses the crystal normally and picks a destination.
      3. The alts teleport to the same homepoint automatically, each from the
         crystal next to it (a rally from anywhere).
      An alt that cannot follow sends the main one /tell and stops:
        "I'm not near a crystal."
        "I do not have that warp."
        "I'm already there."
        "I can't seem to make it work."

    Commands:
      /multiport start  - turn Multiport on for this character (default)
      /multiport stop   - turn Multiport off for this character
      /multiport cancel - cancel a teleport in progress
      /multiport debug  - step-by-step messages (debug raw = packet details)
      (/mp works as a shorthand for /multiport)
      /multiport <index> <main> is used internally (sent to alts via /mso).

    How an alt warps (matches the server's crystal handling):
      touch its crystal once -> wait for the crystal menu -> choose + confirm.
      If the crystal is busy (another character touched it the same instant),
      it touches once more after 1.5 s. 3 packets per warp, 4 at most.

    Anti-spam: one attempt per warp (no auto-retry), at most 10 crystal packets
    per minute, one /tell per 30 s, one warp order per 15 s.
--]]

addon.name    = 'multiport';
addon.author  = 'Ushikai (original plugin), Lua rewrite for personal use';
addon.version = '1.4-lua';
addon.desc    = 'Syncs homepoint teleports across multibox clients.';

require('common');
local chat    = require('chat');
local hptable = require('hptable');

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------
-- Timing (milliseconds)
local STAGGER_STEP_MS     = 3;     -- alt: per name-hash slot (16 slots): touches the crystal 0-45 ms after the order
local MENU_WAIT_MS        = 8000;  -- alt: crystal menu (0x034) not open by then = failed (server can be slow when busy)
local RETOUCH_AFTER_MS    = 1500;  -- alt: no menu yet -> touch ONCE more (a crystal answers only one of two
                                   --      characters touching it at the same instant; seen in game 2026-12-04)
local SAME_ZONE_TIMEOUT_MS = 5000; -- same-zone: no position update by then = failed
local ZONE_OUT_TIMEOUT_MS = 25000; -- cross-zone: no "leaving zone" signal by then = failed
                                   -- (the warp animation plays first; real warps took 12-22 s)
local ZONE_LOAD_TIMEOUT_MS = 20000; -- cross-zone: time allowed for the new zone to load
local FOLLOWER_CLEAR_MS   = 10000; -- drop follower mode after a warp
local TELL_DELAY_MS       = 5000;  -- send the /tell after any zone reload has finished

-- Anti-spam hard limits
local MAX_PACKETS_PER_MIN = 10;    -- crystal packets per character per minute (a warp uses 3)
local TELL_COOLDOWN_MS    = 30000; -- at most one /tell every 30 s
local ORDER_COOLDOWN_MS   = 15000; -- main: one warp order per 15 s; alt: ignore repeats within 15 s

-- Distances
local CRYSTAL_MAX_DIST_SQ = 36;    -- 6 yalms (GetDistance returns squared distance)
local ALREADY_HERE_YALMS  = 12;    -- this close to the destination = already there

-- Messages the alts send to the main
local TELL_NOT_NEAR_CRYSTAL = "I'm not near a crystal.";
local TELL_NO_WARP          = 'I do not have that warp.';
local TELL_CANT_WARP        = "I can't seem to make it work.";
local TELL_ALREADY_HERE     = "I'm already there.";

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------
local s = {
    enabled            = true,   -- /multiport start | stop
    debugMode          = false,  -- false | 'on' | 'raw'
    isFollower         = false,  -- this character is carrying out a warp order

    -- current warp (alt side)
    index              = 0,      -- destination homepoint index
    sameZone           = false,  -- destination is in the current zone
    playerId           = 0,      -- our server ID
    crystalId          = 0,      -- crystal server ID
    crystalIndex       = 0,      -- crystal entity index
    eventPara          = 0,      -- event code of our crystal's menu (from 0x034)
    mainName           = nil,    -- who gave the order (for the /tell)

    -- steps and deadlines (ms)
    pendingTouch       = false, touchAt       = 0,  -- alt: touch the crystal after the stagger
    pendingMenu        = false, menuTimeoutAt = 0,  -- alt: waiting for the crystal menu (0x034)
    retouchAt          = 0,     retouched     = false, -- alt: one extra touch if the crystal was busy
    pendingSameZoneConfirm = false, sameZoneTimeoutAt = 0,
    pendingZoneConfirm = false, zoneTimeoutAt = 0,
    pendingZoneOut     = false, zoneOutTimeoutAt = 0,
    pendingFollowerClear = false, followerClearAt = 0,

    -- main side
    broadcastIndex     = 0,
    broadcastSent      = false,

    -- /tell and anti-spam bookkeeping
    pendingTell        = nil,    -- { to, text, at }
    lastTellAt         = nil,
    lastOrderAt        = nil,    -- main
    lastOrderReceivedAt = nil,   -- alt
    capTripped         = false,
};

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
local logLine; -- set below; writes debug lines to a file in raw mode

local function say(style, text)
    print(chat.header(addon.name):append(style(text)));
    if (s.debugMode == 'raw' and logLine) then logLine(text); end
end
local function msg(text)  say(chat.message, text); end
local function err(text)  say(chat.error,   text); end -- red: a character did not follow
local function warn(text) say(chat.warning, text); end -- orange: notices
local function ok(text)   say(chat.success, text); end -- green: arrivals

-- dbg() = plain description (/multiport debug); raw() = packet details (/multiport debug raw)
local function dbg(fmt, ...)
    if (s.debugMode) then msg(fmt:format(...)); end
end
local function raw(fmt, ...)
    if (s.debugMode == 'raw') then msg('  (raw) ' .. fmt:format(...)); end
end

local function now()    return ashita.time.clock()['ms']; end
local function mm()     return AshitaCore:GetMemoryManager(); end
local function myZone() return mm():GetParty():GetMemberZone(0); end
local function myName() return mm():GetParty():GetMemberName(0) or ''; end

-- Raw-debug log file, one per character: addons\multiport\logs\<name>.log
-- (the game's own chat log files are not reliable for this).
logLine = function (text)
    pcall(function ()  -- a file problem must never interrupt a warp
        local dir = addon.path .. 'logs\\';
        if (not ashita.fs.exists(dir)) then ashita.fs.create_dir(dir); end
        local name = myName();
        if (name == '') then name = 'unknown'; end
        local f = io.open(dir .. name .. '.log', 'a');
        if (f) then
            -- wall-clock time plus a millisecond counter (the counter shows the exact order/gaps)
            f:write(os.date('%Y-%m-%d %H:%M:%S'), ('  [%9d ms]  '):format(now()), text, '\n');
            f:close();
        end
    end);
end

local function hpName(index)
    local d = hptable[index];
    return d and d.name or ('homepoint %d'):format(index);
end

-- Packet field readers (0-based offsets)
local function u8(data, off)  return data:byte(off + 1); end
local function u16(data, off) return struct.unpack('H', data, off + 1); end
local function u32(data, off) return struct.unpack('L', data, off + 1); end

---------------------------------------------------------------------------
-- Sending (with the hard packet cap)
---------------------------------------------------------------------------
local sentTimes = {};

local function send(id, packed)
    local t = now();
    local recent = {};
    for _, st in ipairs(sentTimes) do
        if (t - st < 60000) then recent[#recent + 1] = st; end
    end
    sentTimes = recent;

    if (#sentTimes >= MAX_PACKETS_PER_MIN) then
        s.capTripped = true; -- teleport is stopped on the next frame
        return;
    end
    sentTimes[#sentTimes + 1] = t;
    AshitaCore:GetPacketManager():AddOutgoingPacket(id, packed:totable());
end

-- 0x01A: touch the crystal (28 bytes)
local function sendInteract()
    send(0x1A, struct.pack('LLHHLLLL', 0, s.crystalId, s.crystalIndex, 0, 0, 0, 0, 0));
end

-- 0x05B: menu choice (mode 1) / finish (mode 0) (20 bytes)
local function send05B(endPara, mode)
    send(0x5B, struct.pack('LLLHHHH', 0, s.playerId, endPara, s.crystalIndex, mode, myZone(), s.eventPara));
end

-- 0x05C: same-zone warp - finish with our new position (32 bytes)
local function send05C(dest)
    send(0x5C, struct.pack('LfffLLHHHBB',
        0, dest.x, dest.y, dest.z,
        s.playerId,
        s.index * 65536 + 0x0003,
        myZone(), s.eventPara, s.crystalIndex,
        0x01, dest.rot % 256));
end

---------------------------------------------------------------------------
-- State reset, error safety net, /tell
---------------------------------------------------------------------------
local function resetState()
    s.pendingTouch            = false;
    s.pendingMenu             = false;
    s.pendingSameZoneConfirm  = false;
    s.pendingZoneConfirm      = false;
    s.pendingZoneOut          = false;
    s.pendingFollowerClear    = false;
    s.isFollower              = false;
end

-- Runs an event handler; an unexpected Lua error becomes one readable red line
-- and stops the teleport instead of printing a stack trace.
local function safe(where, fn)
    return function (e)
        local okay, problem = pcall(fn, e);
        if (not okay) then
            pcall(resetState);
            local first = tostring(problem):match('[^\r\n]*') or '?';
            err(('Something went wrong (%s), so the teleport was stopped. Details: %s'):format(where, first));
        end
    end
end

-- Queue a /tell to the main (sent later by flushTell; never to ourselves).
local function tellMain(text)
    if (s.mainName == nil or s.mainName == '' or s.mainName:lower() == myName():lower()) then
        return false;
    end
    s.pendingTell = { to = s.mainName, text = text, at = now() + TELL_DELAY_MS };
    return true;
end

-- Every frame: send the queued /tell once the zone has finished loading.
local function flushTell(t)
    local pt = s.pendingTell;
    if (pt == nil or t < pt.at) then return; end
    if ((myZone() or 0) == 0) then
        pt.at = t + 1000; -- still loading
        return;
    end
    s.pendingTell = nil;
    if (s.lastTellAt ~= nil and t - s.lastTellAt < TELL_COOLDOWN_MS) then
        warn(('Not sending another /tell to %s so soon (anti-spam limit: one every %d s).'):format(pt.to, TELL_COOLDOWN_MS / 1000));
        return;
    end
    s.lastTellAt = t;
    AshitaCore:GetChatManager():QueueCommand(1, ('/tell %s %s'):format(pt.to, pt.text));
    msg(('Told %s: %s'):format(pt.to, pt.text));
end

-- Stop this warp, show why, and tell the main.
local function giveUp(tellText, localText, notAProblem)
    local willTell = tellMain(tellText);
    local text = localText .. (willTell and (' Telling %s in a moment...'):format(s.mainName) or '');
    if (notAProblem) then ok(text); else err(text); end
    resetState();
end

local function arrived()
    ok(('Arrived at %s.'):format(hpName(s.index)));
    s.pendingFollowerClear = true;
    s.followerClearAt      = now() + 2000;
end

---------------------------------------------------------------------------
-- Start a warp (alt side)
---------------------------------------------------------------------------

-- The nearest homepoint crystal to this character (any crystal - each character can
-- warp from its own). Reads the game's local entity list once per order: no network.
-- Returns the entity index and squared distance, or nil.
local function findNearestCrystal()
    local entity = mm():GetEntity();
    local best, bestDist = nil, nil;
    for i = 0, 1023 do
        if (bit.band(entity:GetRenderFlags0(i) or 0, 0x200) == 0x200) then
            local name = entity:GetName(i);
            if (name ~= nil and name:find('^Home Point') ~= nil) then
                local dist = entity:GetDistance(i) or 9999;
                if (bestDist == nil or dist < bestDist) then
                    best, bestDist = i, dist;
                end
            end
        end
    end
    return best, bestDist;
end

-- true when this character is standing at the destination homepoint already.
local function alreadyAt(dest)
    if (not dest.known or myZone() ~= dest.zone) then
        return false;
    end
    local entity = mm():GetEntity();
    local me = mm():GetParty():GetMemberTargetIndex(0);
    -- Ashita: X/Y = ground plane, Z = height. Homepoint table: x/z = ground, y = height.
    local dx = (entity:GetLocalPositionX(me) or 0) - dest.x;
    local dy = (entity:GetLocalPositionY(me) or 0) - dest.z;
    return math.sqrt(dx * dx + dy * dy) <= ALREADY_HERE_YALMS;
end

local function startWarp(index)
    resetState();
    s.isFollower           = true;
    s.index                = index;

    local dest = hptable[index];
    if (dest == nil) then
        giveUp(TELL_CANT_WARP, ('Unknown homepoint (number %d) - it is not in the homepoint list.'):format(index));
        return;
    end

    if (alreadyAt(dest)) then
        giveUp(TELL_ALREADY_HERE, ('Already at %s - no warp needed.'):format(dest.name), true);
        return;
    end

    local crystalIndex, distSq = findNearestCrystal();
    if (crystalIndex == nil or distSq > CRYSTAL_MAX_DIST_SQ) then
        giveUp(TELL_NOT_NEAR_CRYSTAL, crystalIndex == nil
            and 'No homepoint crystal nearby - not warping.'
            or ('The nearest homepoint crystal is %.1f yalms away (max 6) - not warping.'):format(math.sqrt(distSq)));
        return;
    end

    s.crystalIndex = crystalIndex;
    s.crystalId    = mm():GetEntity():GetServerId(crystalIndex);
    dbg('Using the nearest homepoint crystal (%.1f yalms away).', math.sqrt(distSq));
    s.playerId     = mm():GetParty():GetMemberServerId(0);
    s.sameZone     = (dest.zone == myZone());

    if (s.sameZone and not dest.known) then
        giveUp(TELL_CANT_WARP, ('Cannot warp within the same zone to %s: its position is unknown.'):format(dest.name));
        return;
    end

    msg(('Teleporting to %s...'):format(dest.name));
    dbg(s.sameZone and 'Destination is in this zone - using the same-zone warp.'
                    or 'Destination is in another zone - using the zone-change warp.');
    raw('index:%d crystal:%04X/%08X zone:%d->%d', index, s.crystalIndex, s.crystalId, myZone(), dest.zone);

    -- Spread the alts out (fixed per character, based on the name), then touch the crystal once.
    local name, hash = myName(), 0;
    for i = 1, #name do
        hash = (hash * 31 + name:byte(i)) % 4294967296;
    end
    local stagger = (hash % 16) * STAGGER_STEP_MS;

    s.pendingTouch = true;
    s.touchAt      = now() + stagger;
    dbg('Touching the crystal in %.2f s.', stagger / 1000);
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------
ashita.events.register('command', 'multiport_command', safe('command', function (e)
    local args = e.command:args();
    if (#args < 1) then return; end

    local cmd = args[1]:lower();
    if (cmd ~= '/multiport' and cmd ~= '/mp') then return; end
    e.blocked = true;

    local sub = (args[2] or ''):lower();

    if (sub == 'start') then
        s.enabled = true;
        ok('Multiport ON - this character will send its alts along and follow homepoint warps.');
    elseif (sub == 'stop') then
        resetState();
        s.enabled = false;
        warn('Multiport OFF - this character will not send or follow homepoint warps. Type /multiport start to turn it back on.');
    elseif (sub == 'cancel') then
        resetState();
        msg('Teleport cancelled. Multiport stays on.');
    elseif (sub == 'debug') then
        if ((args[3] or ''):lower() == 'raw') then
            s.debugMode = 'raw';
            msg('Debug messages on, including packet details. Type /multiport debug to turn off.');
        elseif (s.debugMode) then
            s.debugMode = false;
            msg('Debug messages off.');
        else
            s.debugMode = 'on';
            msg('Debug messages on. (/multiport debug raw also shows packet details.)');
        end
    elseif (sub == '' or sub == 'help') then
        msg(('Multiport is %s on this character.'):format(s.enabled and 'ON' or 'OFF'));
        msg('/multiport start  - turn on (send alts along / follow warps)');
        msg('/multiport stop   - turn off on this character');
        msg('/multiport cancel - cancel a warp in progress');
        msg('/multiport debug  - step-by-step messages for troubleshooting (debug raw = packet details)');
    elseif (not e.injected) then
        warn('Use the homepoint crystal directly. /multiport <index> is for alts only.');
    else
        -- Warp order from the main: /multiport <index> <mainName>
        local index = tonumber(args[2]);
        if (index == nil) then return; end

        if (not s.enabled) then
            warn(('Multiport is OFF on this character - not following to %s. (/multiport start to turn on)'):format(hpName(index)));
            return;
        end

        local t = now();
        if (s.lastOrderReceivedAt ~= nil and t - s.lastOrderReceivedAt < ORDER_COOLDOWN_MS) then
            warn(('Ignoring a repeated warp order (anti-spam limit: one every %d s).'):format(ORDER_COOLDOWN_MS / 1000));
            return;
        end
        s.lastOrderReceivedAt = t;

        s.mainName = args[3];

        dbg('Got the warp order from the main: %s.', hpName(index));
        startWarp(index);
    end
end));

---------------------------------------------------------------------------
-- Outgoing packets (main side: notice the homepoint choice and send the order)
---------------------------------------------------------------------------
ashita.events.register('packet_out', 'multiport_packet_out', safe('packet_out', function (e)
    if (e.injected or e.id ~= 0x5B) then return; end

    local d    = e.data;
    local mode = u16(d, 14);
    local step = u8(d, 8);

    if (s.debugMode) then
        if (mode == 0x0001 and step == 0x08) then
            dbg('Menu: chose "Teleport".');
        elseif (mode == 0x0001 and step == 0x02) then
            dbg('Menu: picked %s.', hpName(u16(d, 10)));
        elseif (mode == 0x0000 and step == 0x02) then
            dbg('Menu: confirmed the teleport.');
        elseif (mode == 0x0000 and step == 0x03) then
            dbg('Menu: confirmed the same-zone teleport.');
        else
            dbg('Menu: closed or chose another option.');
        end
        raw('0x05B out UniqueNo:%08X EndPara:%08X ActIndex:%04X Mode:%04X EventNum:%04X EventPara:%04X',
            u32(d, 4), u32(d, 8), u16(d, 12), mode, u16(d, 16), u16(d, 18));
    end

    if (mode == 0x0001) then
        s.broadcastSent = false;
        if (step == 0x02) then
            s.broadcastIndex = u16(d, 10); -- the destination that was picked
        end
        return;
    end

    -- Teleport confirmed: send the order to the alts (once).
    if (mode ~= 0x0000 or (step ~= 0x02 and step ~= 0x03) or s.broadcastSent) then return; end
    s.broadcastSent = true;

    if (s.isFollower or not s.enabled) then
        s.isFollower = false;
        return;
    end

    local t = now();
    if (s.lastOrderAt ~= nil and t - s.lastOrderAt < ORDER_COOLDOWN_MS) then
        warn(('Not sending alts again so soon (anti-spam limit: one warp order every %d s).'):format(ORDER_COOLDOWN_MS / 1000));
        return;
    end
    s.lastOrderAt = t;

    local order = ('/mso /multiport %d %s'):format(s.broadcastIndex, myName());
    raw('broadcast %s', order);
    msg(('Sending alts to %s.'):format(hpName(s.broadcastIndex)));
    AshitaCore:GetChatManager():QueueCommand(1, order);
end));

---------------------------------------------------------------------------
-- Incoming packets (alt side)
--
-- How the server handles a crystal (LandSandBoat source):
--   touch (0x01A) -> immediate 0x052 "released" (sent for every touch, NOT the menu)
--                 -> the crystal then opens its menu with 0x034 (can be late when busy)
--   choices (0x05B / 0x05C) are only accepted while that menu is open.
---------------------------------------------------------------------------
local SERVER_SAYS = {
    [0x00A] = 'Server: loaded the new zone.',
    [0x034] = 'Server: opened the crystal menu (hidden on this alt).',
    [0x063] = 'Server: sent the homepoint list (hidden on this alt).',
    [0x065] = 'Server: moved the character.',
};

-- Very frequent packets left out of the raw log (entity/character updates, chat, combat).
local RAW_NOISE = {
    [0x00D] = true, [0x00E] = true, [0x017] = true, [0x028] = true, [0x029] = true,
    [0x037] = true, [0x038] = true, [0x0DD] = true, [0x0DF] = true, [0x0C8] = true,
    [0x0D2] = true,
};

-- The crystal menu is open: answer it exactly like the main did.
-- (A homepoint this character does not have is refused by the server, which
-- reloads the character into its own zone; that is detected on arrival.)
local function answerMenu()
    local dest = hptable[s.index];
    if (s.sameZone) then
        send05C(dest);
        send05B(0x00000003, 0x0000);
        dbg('Sent the same-zone warp to %s - waiting for the server to move the character.', dest.name);
        s.pendingSameZoneConfirm = true;
        s.sameZoneTimeoutAt      = now() + SAME_ZONE_TIMEOUT_MS;
    else
        send05B(s.index * 65536 + 0x0002, 0x0001); -- choose the destination
        send05B(s.index * 65536 + 0x0002, 0x0000); -- confirm
        dbg('Chose %s and confirmed - waiting for the server to start the zone change.', dest.name);
        local t = now();
        s.pendingZoneConfirm = true;
        s.pendingZoneOut     = true;
        s.zoneOutTimeoutAt   = t + ZONE_OUT_TIMEOUT_MS;
        s.zoneTimeoutAt      = t + ZONE_OUT_TIMEOUT_MS + ZONE_LOAD_TIMEOUT_MS;
    end
    s.pendingFollowerClear = true;
    s.followerClearAt      = now() + FOLLOWER_CLEAR_MS;
end

ashita.events.register('packet_in', 'multiport_packet_in', safe('packet_in', function (e)
    if (not s.isFollower) then return; end

    local id = e.id;
    local d  = e.data;

    if (s.debugMode) then
        if (SERVER_SAYS[id]) then dbg(SERVER_SAYS[id]); end
        if (not RAW_NOISE[id]) then raw('IN id:%03X size:%d', id, e.size); end
    end

    -- The crystal menu opened (0x034 with params, or 0x032 without).
    if ((id == 0x034 and #d >= 0x30) or (id == 0x032 and #d >= 0x10)) then
        e.blocked = true;
        if (not s.pendingMenu) then return; end
        local actOff = (id == 0x034) and 0x28 or 0x08;
        local actIndex, eventPara = u16(d, actOff), u16(d, actOff + 4);
        raw('menu actIndex:%04X eventPara:%04X', actIndex, eventPara);
        -- Valhalla often sends ActIndex 0 in the crystal menu, so 0 counts as ours;
        -- only a menu that names a different NPC is ignored.
        if (actIndex ~= s.crystalIndex and actIndex ~= 0) then return; end
        s.pendingMenu = false;
        s.eventPara   = eventPara; -- each crystal has its own event code
        answerMenu();
        return;
    end

    -- Cross-zone: the server started the zone change (warp accepted).
    if (id == 0x00B and s.pendingZoneConfirm and s.pendingZoneOut) then
        s.pendingZoneOut = false;
        s.zoneTimeoutAt  = now() + ZONE_LOAD_TIMEOUT_MS;
        dbg('Server accepted the warp - leaving the zone.');
        return;
    end

    -- Cross-zone: arrived somewhere.
    if (id == 0x00A and s.pendingZoneConfirm) then
        s.pendingZoneConfirm = false;
        s.pendingZoneOut     = false;
        local zoneNo = u16(d, 48);
        local dest   = hptable[s.index];
        raw('0x00A zone:%d target:%d', zoneNo, dest.zone);
        if (zoneNo == dest.zone) then
            arrived();
        else
            -- Refused: the server reloaded us into another zone (in game: the one we were in).
            local rm = AshitaCore:GetResourceManager();
            local zname = rm:GetString('zones.names', zoneNo);
            if (zname == nil or zname == '') then zname = rm:GetString('zones', zoneNo); end
            if (zname == nil or zname == '') then zname = 'zone ' .. zoneNo; end
            giveUp(TELL_NO_WARP, ('The server sent this character back to %s instead of %s (homepoint not unlocked).'):format(zname, dest.name));
        end
        return;
    end

    -- Keep the rest of the crystal menu hidden on alts.
    if (id == 0x063 or id == 0x05B) then
        e.blocked = true;
        return;
    end

    -- Same-zone: position update = arrived (left unblocked so the client moves).
    if (id == 0x065 and s.pendingSameZoneConfirm) then
        s.pendingSameZoneConfirm = false;
        arrived();
    end
end));

---------------------------------------------------------------------------
-- Every frame: timed steps and deadlines
---------------------------------------------------------------------------
ashita.events.register('d3d_present', 'multiport_present', safe('d3d_present', function ()
    local t = now();

    if (s.capTripped) then
        s.capTripped = false;
        resetState();
        err(('Safety limit reached (%d crystal packets in one minute) - teleport stopped to avoid spamming the server. Wait a minute and try again.'):format(MAX_PACKETS_PER_MIN));
        return;
    end

    flushTell(t);
    if (not s.isFollower) then return; end

    -- Touch the crystal once, then wait for its menu.
    if (s.pendingTouch and t >= s.touchAt) then
        s.pendingTouch  = false;
        sendInteract();
        s.pendingMenu   = true;
        s.menuTimeoutAt = t + MENU_WAIT_MS;
        s.retouchAt     = t + RETOUCH_AFTER_MS;
        s.retouched     = false;
        dbg('Touching the homepoint crystal - waiting for its menu.');
        return;
    end

    -- The crystal did not answer yet (probably busy with another character's touch):
    -- touch it one more time. Same attempt, at most once.
    if (s.pendingMenu and not s.retouched and t >= s.retouchAt) then
        s.retouched = true;
        sendInteract();
        dbg('The crystal did not answer - touching it once more (it may have been busy with another character).');
        return;
    end

    -- The crystal menu never opened (one attempt only - no retry).
    if (s.pendingMenu and t >= s.menuTimeoutAt) then
        s.pendingMenu = false;
        giveUp(TELL_CANT_WARP, ('The crystal did not respond, so this character could not teleport to %s.'):format(hpName(s.index)));
        return;
    end

    -- Cross-zone deadline passed.
    if (s.pendingZoneConfirm and (t >= s.zoneTimeoutAt or (s.pendingZoneOut and t >= s.zoneOutTimeoutAt))) then
        s.pendingZoneConfirm = false;
        s.pendingZoneOut     = false;
        if (myZone() == hptable[s.index].zone) then
            arrived(); -- landed, the arrival signal was just missed
        else
            giveUp(TELL_CANT_WARP, ('Could not teleport to %s.'):format(hpName(s.index)));
        end
        return;
    end

    -- Same-zone deadline passed.
    if (s.pendingSameZoneConfirm and t >= s.sameZoneTimeoutAt) then
        s.pendingSameZoneConfirm = false;
        giveUp(TELL_CANT_WARP, ('Could not teleport to %s.'):format(hpName(s.index)));
        return;
    end

    if (s.pendingFollowerClear and t >= s.followerClearAt and not s.pendingZoneConfirm and not s.pendingSameZoneConfirm) then
        s.pendingFollowerClear = false;
        s.isFollower = false;
    end
end));
ashita.events.register('load', 'multiport_load', function ()
    msg('Loaded. Stand every character next to a homepoint crystal (any crystal), then use the crystal on your main.');
end);
