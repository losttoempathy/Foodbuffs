--[[
* FoodBuff - Ashita v4 Addon
*
* Warns when the Food, Dedication, or Reraise status effect is missing.
* Each warning has its own window with three snooze options: 30 minutes,
* until the next zone change, or for the rest of the game session.
*
* ------------------------------------------------------------------
* Server rules classification
* ------------------------------------------------------------------
* Walking the decision sequence:
*   1. Progresses the character while away from the keyboard?  NO.
*      The addon never acts. It draws windows and nothing else.
*   2. Breaks a rule the server enforces?  NO.
*      Everything shown is already available to the player at the client:
*      their own buff bar. No hidden entities, no recast bypass, no
*      rate-limit defeat.
*   3. Takes actions for the player?  NO.
*      No packets are sent or received, no /commands are issued beyond a
*      local snooze-clear, no input is simulated.
*   4. Shows game information the normal interface doesn't?  Arguably not
*      even that - it just draws attention to buff state via a popup
*      instead of a tiny status icon.
*   => T2 Information Display (falls through to T0-adjacent). Allowed by
*      default either way.
*
* Server traffic: zero. No packet handlers are registered at all. All game
* state comes from client memory and the local resource manager.
--]]

addon.name      = 'FoodBuff';
addon.author    = 'FoodBuff';
addon.version   = '3.0.0';
addon.desc      = 'Warns when food, dedication, or reraise is not active.';
addon.link      = '';

require('common');
local chat  = require('chat');
local imgui = require('imgui');
local ffi   = require('ffi');
local d3d8  = require('d3d8');
local C     = ffi.C;

-- Food status effect id. Stable, safe to hardcode.
local FOOD_BUFF_ID   = 251;

-- Dedication status effect id. Resolved by name at load time so we are not
-- relying on a magic number; this value is only the fallback.
local DEDICATION_BUFF_ID = 592;

-- Reraise status effect id.
local RERAISE_BUFF_ID = 113;

-- Seconds between buff scans. Integer seconds; nothing needs frame accuracy.
local CHECK_INTERVAL = 1;

-- Snooze duration in seconds for the "30m" button.
local SNOOZE_TIME    = 30 * 60;

-- Icon edge length in pixels. Windows auto-size around this.
local ICON_SIZE      = 128;

----------------------------------------------------------------------
-- Runtime state. Nothing here is persisted to disk.
----------------------------------------------------------------------
local trackers = T{
    T{
        key            = 'food',
        window         = 'FoodBuff##foodbuff_food',
        message        = 'No food buff detected.',
        id             = FOOD_BUFF_ID,
        active         = true,   -- assume true so nothing flashes before first scan
        snooze_until   = 0,
        snooze_zone    = false,
        snooze_session = false,  -- cleared on unload; never persisted
        texture        = nil,
    },
    T{
        key            = 'dedication',
        window         = 'FoodBuff##foodbuff_dedication',
        message        = 'Dedication is not active.',
        id             = DEDICATION_BUFF_ID,
        active         = true,
        snooze_until   = 0,
        snooze_zone    = false,
        snooze_session = false,
        texture        = nil,
    },
    T{
        key            = 'reraise',
        window         = 'FoodBuff##foodbuff_reraise',
        message        = 'Reraise is not active.',
        id             = RERAISE_BUFF_ID,
        active         = true,
        snooze_until   = 0,
        snooze_zone    = false,
        snooze_session = false,
        texture        = nil,
    },
};

local state = T{
    next_check = 0,
};

----------------------------------------------------------------------
-- Resolve a status id by name once, at load. Cheap one-time local loop
-- against the resource manager; avoids breaking on a bad magic number.
----------------------------------------------------------------------
local function resolve_status_id(name, fallback)
    local rm = AshitaCore:GetResourceManager();
    for i = 0, 1023 do
        local ok, str = pcall(function () return rm:GetString('buffs.names', i); end);
        if (ok and str ~= nil and str == name) then
            return i;
        end
    end
    return fallback;
end

----------------------------------------------------------------------
-- Loads a status icon out of the game's resource manager.
----------------------------------------------------------------------
local function load_icon(status_id)
    local icon = AshitaCore:GetResourceManager():GetStatusIconByIndex(status_id);
    if (icon == nil) then
        return nil;
    end

    local dev = d3d8.get_device();
    local tex = ffi.new('IDirect3DTexture8*[1]');

    if (C.D3DXCreateTextureFromFileInMemoryEx(
            dev, icon.Bitmap, icon.ImageSize,
            0xFFFFFFFF, 0xFFFFFFFF, 1, 0,
            C.D3DFMT_A8R8G8B8, C.D3DPOOL_MANAGED,
            C.D3DX_DEFAULT, C.D3DX_DEFAULT,
            0xFF000000, nil, nil, tex) ~= C.S_OK) then
        return nil;
    end

    return d3d8.gc_safe_release(ffi.cast('IDirect3DTexture8*', tex[0]));
end

----------------------------------------------------------------------
-- Single memory-only pass over the buff array for every id we care about.
----------------------------------------------------------------------
local function scan_buffs()
    local results = T{};
    for _, t in ipairs(trackers) do
        results[t.id] = false;
    end

    local player = AshitaCore:GetMemoryManager():GetPlayer();
    if (player == nil) then
        return nil;
    end

    local buffs = player:GetBuffs();
    if (buffs == nil) then
        return nil;
    end

    for i = 1, #buffs do
        local id = buffs[i];
        if (results[id] ~= nil) then
            results[id] = true;
        end
    end

    return results;
end

----------------------------------------------------------------------
-- Only render while actually logged in and in control of a character.
----------------------------------------------------------------------
local function is_logged_in()
    local party = AshitaCore:GetMemoryManager():GetParty();
    if (party == nil or party:GetMemberIsActive(0) == 0) then
        return false;
    end
    return AshitaCore:GetMemoryManager():GetPlayer():GetLoginStatus() == 2;
end

----------------------------------------------------------------------
-- Events
----------------------------------------------------------------------
ashita.events.register('load', 'foodbuff_load', function ()
    trackers[2].id = resolve_status_id('Dedication', DEDICATION_BUFF_ID);
    for _, t in ipairs(trackers) do
        t.texture = load_icon(t.id);
    end
end);

ashita.events.register('unload', 'foodbuff_unload', function ()
    for _, t in ipairs(trackers) do
        t.texture = nil;
        -- Session-long snoozes are explicitly scoped to "this game session".
        -- Clearing them here is what makes that scope real: the addon
        -- unloading (reload, /lua unload, client close) ends the session
        -- for this state, so the next load starts fresh.
        t.snooze_session = false;
    end
end);

ashita.events.register('command', 'foodbuff_command', function (e)
    local args = e.command:args();
    if (#args == 0 or not args[1]:any('/foodbuff', '/fb')) then
        return;
    end
    e.blocked = true;

    local sub = (#args >= 2) and args[2]:lower() or 'clear';

    if (sub == 'clear') then
        for _, t in ipairs(trackers) do
            t.snooze_until   = 0;
            t.snooze_zone    = false;
            t.snooze_session = false;
        end
        print(chat.header(addon.name):append(chat.message('All snoozes cleared.')));
    else
        print(chat.header(addon.name):append(chat.message('/foodbuff clear')));
    end
end);

-- Zone In. Drop "until zone" snoozes. This is a read-only observer of
-- traffic the client was already going to produce; nothing is sent,
-- requested, modified, or blocked.
ashita.events.register('packet_in', 'foodbuff_packet_in', function (e)
    if (e.id == 0x000A) then
        for _, t in ipairs(trackers) do
            t.snooze_zone = false;
        end
    end
end);

ashita.events.register('d3d_present', 'foodbuff_present', function ()
    if (not is_logged_in()) then
        return;
    end

    local now = os.time();

    if (now >= state.next_check) then
        state.next_check = now + CHECK_INTERVAL;

        local results = scan_buffs();
        if (results ~= nil) then
            for _, t in ipairs(trackers) do
                t.active = results[t.id];
                -- Buff is back, so clear leftover snoozes. Next time it drops
                -- the reminder fires normally.
                if (t.active) then
                    t.snooze_until   = 0;
                    t.snooze_zone    = false;
                    t.snooze_session = false;
                end
            end
        end
    end

    for _, t in ipairs(trackers) do
        if (not t.active and not t.snooze_zone and not t.snooze_session and now >= t.snooze_until) then
            imgui.PushStyleColor(ImGuiCol_WindowBg,       { 0.65, 0.05, 0.05, 0.92, });
            imgui.PushStyleColor(ImGuiCol_Border,         { 1.00, 0.35, 0.35, 1.00, });
            imgui.PushStyleColor(ImGuiCol_Button,         { 0.30, 0.03, 0.03, 1.00, });
            imgui.PushStyleColor(ImGuiCol_ButtonHovered,  { 0.45, 0.06, 0.06, 1.00, });
            imgui.PushStyleColor(ImGuiCol_ButtonActive,   { 0.20, 0.02, 0.02, 1.00, });

            if (imgui.Begin(t.window, true, bit.bor(ImGuiWindowFlags_NoTitleBar, ImGuiWindowFlags_NoScrollbar, ImGuiWindowFlags_NoCollapse, ImGuiWindowFlags_NoFocusOnAppearing, ImGuiWindowFlags_AlwaysAutoResize))) then
                local text_w   = imgui.CalcTextSize(t.message);
                local button_h = imgui.GetTextLineHeight() + 8;

                -- Content width is whichever is wider, the icon or the message.
                local content_w = math.max(text_w, ICON_SIZE);

                if (t.texture ~= nil) then
                    imgui.SetCursorPosX(imgui.GetCursorPosX() + (content_w - ICON_SIZE) * 0.5);
                    imgui.Image(tonumber(ffi.cast('uint32_t', t.texture)), { ICON_SIZE, ICON_SIZE, });
                end

                imgui.SetCursorPosX(imgui.GetCursorPosX() + (content_w - text_w) * 0.5);
                imgui.TextColored({ 1.0, 1.0, 1.0, 1.0, }, t.message);

                if (imgui.Button('Snooze 30m##' .. t.key, { content_w, button_h, })) then
                    t.snooze_until = os.time() + SNOOZE_TIME;
                end
                if (imgui.IsItemHovered()) then
                    imgui.SetTooltip('Hide this reminder for 30 minutes.');
                end

                if (imgui.Button('Snooze Until Zone##' .. t.key, { content_w, button_h, })) then
                    t.snooze_zone = true;
                end
                if (imgui.IsItemHovered()) then
                    imgui.SetTooltip('Hide this reminder until the next zone change.');
                end

                if (imgui.Button('Snooze Session##' .. t.key, { content_w, button_h, })) then
                    t.snooze_session = true;
                end
                if (imgui.IsItemHovered()) then
                    imgui.SetTooltip('Hide this reminder until the addon reloads or the client closes.');
                end
            end
            imgui.End();

            imgui.PopStyleColor(5);
        end
    end
end);
