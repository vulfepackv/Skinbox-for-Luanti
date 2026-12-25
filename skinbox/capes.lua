-- Capes and elytra: a shared library like the skins one, worn as an entity
-- attached to the player's back. Loaded by init.lua, which passes its helpers in.
local api = ...
local S, F, esc, cut, wrapped = api.S, api.F, api.esc, api.cut, api.wrapped
local is_mod, removed, blocked = api.is_mod, api.removed, api.blocked

local PER_PAGE, MAX_LENGTH = api.PER_PAGE, api.MAX_LENGTH
local MAX_CODE = 24000

local capes = api.load("capes") -- name -> {uid, author, desc, code, owner, private}
local drafts = {}
local M = {}

--------------------------------------------------------------------------------
-- Codes: "cape:", "elytra:" or "cape+elytra:" followed by a base64 PNG
--------------------------------------------------------------------------------

local KINDS = {
  ["cape"] = {cape = true},
  ["elytra"] = {elytra = true},
  ["cape+elytra"] = {cape = true, elytra = true},
}

-- Returns {code, data, scale, cape, elytra}, or nil and a message
local function parse(code)
  code = (code or ""):gsub("%s", "")
  if #code > MAX_CODE + 12 then return nil, S("That cape code is too large.") end
  local kind, data = code:match("^([%a+]+):(.*)$")
  if kind == "slim" then return nil, S("That is a skin code. Use the Skins tab.") end
  local has = KINDS[kind]
  local raw = has and core.decode_base64(data)
  if not raw or raw:sub(1, 8) ~= "\137PNG\r\n\26\n" then
    return nil, S("Paste a cape code from the picker.")
  end
  if raw:sub(-8) ~= "IEND\174B`\130" then
    return nil, S("That code is incomplete. Copy it again.")
  end
  local function u32(i)
    local a, b, c, d = raw:byte(i, i + 3)
    return d and a * 16777216 + b * 65536 + c * 256 + d or 0
  end
  local w, h = u32(17), u32(21)
  if (w ~= 64 and w ~= 128 and w ~= 256) or h * 2 ~= w then
    return nil, S("The cape must be 64x32, 128x64 or 256x128.")
  end
  return {code = code, data = data, scale = w / 64, cape = has.cape, elytra = has.elytra}
end

-- Decoding is repeated work, so remember codes that were good
local parsed = setmetatable({}, {__mode = "v"})
local function profile(code)
  local p = parsed[code]
  if p then return p end
  local err
  p, err = parse(code)
  if p then parsed[code] = p end
  return p, err
end

local function tex(p) return "[png:" .. p.data end
local function hash(p) return core.sha1(p.data) end

-- The outside of the cape, or of a wing when there is no cape
local function icon(p)
  local x, y, w, h = 1, 1, 10, 16
  if not p.cape then x, y, w, h = 36, 2, 10, 20 end
  local k = p.scale
  return ("[combine:%dx%d:-%d,-%d=%s"):format(w * k, h * k, x * k, y * k, esc(tex(p)))
end

--------------------------------------------------------------------------------
-- The entity on the player's back
--------------------------------------------------------------------------------

local STEP = 0.1     -- seconds between pose updates
local OPEN_SPEED = 7 -- falling faster than this spreads the wings
local states = {}    -- player name -> {code, mode, shape, obj, mesh, cur, sent, open, painted}

core.register_entity("skinbox:back", {
  initial_properties = {
    visual = "mesh",
    mesh = "skinbox_cape.b3d",
    textures = {"blank.png"},
    physical = false,
    pointable = false,
    collide_with_objects = false,
    collisionbox = {0, 0, 0, 0, 0, 0},
    backface_culling = false,
    use_texture_alpha = false,
    static_save = false,
  },
  on_activate = function(self, staticdata)
    if staticdata ~= "worn" then self.object:remove() end
  end,
  on_detach = function(self) self.object:remove() end,
  on_punch = function() return true end,
})

local function drop(state)
  if state.obj and state.obj:is_valid() then state.obj:remove() end
  state.obj = nil
end

-- Mineclonia and VoxeLibre paint wings onto the player while the elytra item is
-- worn. If the player's code has elytra in it, that layer is made blank and the
-- entity takes its place. Only the look changes: flight, durability and
-- enchantments stay with the game.
local function wears_item(player)
  if not api.mcl then return false end
  local item = player:get_inventory():get_stack("armor", 3):get_name()
  return core.get_item_group(item, "elytra") > 0
end

local can_replace = {} -- elytra item name -> true once its texture is wrapped

local function replaces(player)
  local state = states[player:get_player_name()]
  local p = state and profile(state.code)
  return p and p.elytra or false
end

if api.mcl then
  core.register_on_mods_loaded(function()
    local found = {}
    for id, def in pairs(core.registered_items) do
      if (def.groups and def.groups.elytra or 0) > 0 and def._mcl_armor_texture then
        found[id] = def._mcl_armor_texture
      end
    end
    for id, old in pairs(found) do
      core.override_item(id, {_mcl_armor_texture = function(obj, ...)
        -- Mobs and armor stands keep the game's wings
        if obj and obj:is_player() and replaces(obj) then return "blank.png" end
        if type(old) == "function" then return old(obj, ...) end
        return old
      end})
      can_replace[id] = true
    end
  end)
end

-- Have the game paint the player's armor again
local function repaint(player)
  if core.global_exists("mcl_armor") and mcl_armor.update then mcl_armor.update(player) end
end

-- What to show now: "cape", "elytra", or nil to leave the back to the game
local function shape(player, state)
  if not wears_item(player) then return state.mode end
  local item = player:get_inventory():get_stack("armor", 3):get_name()
  return can_replace[item] and replaces(player) and "elytra" or nil
end

-- Is the player gliding with the game's elytra?
local function gliding(player)
  if not api.mcl then return false end
  local e
  if core.global_exists("mcl_playerplus") and mcl_playerplus.elytra then -- VoxeLibre
    e = mcl_playerplus.elytra[player]
  end
  if not e and mcl_player.players and mcl_player.players[player] then -- Mineclonia
    e = mcl_player.players[player].elytra
  end
  return type(e) == "table" and e.active or false
end

local function spawn(player, state, mode)
  drop(state)
  local p = profile(state.code)
  local obj = p and core.add_entity(player:get_pos(), "skinbox:back", "worn")
  if not obj then return end
  local mesh = player:get_properties().mesh
  obj:set_properties({mesh = "skinbox_" .. mode .. ".b3d", textures = {tex(p)}})
  -- Between the shoulders, in the space of the Body bone
  local pos = (mesh or ""):find("mcl_armor_character", 1, true) and
    vector.new(0, 6.765, 1.2) or vector.new(0, 6.3, 1.05)
  obj:set_attach(player, "Body", pos, vector.zero())
  state.obj, state.mesh, state.shape = obj, mesh, mode
  state.sent, state.cur = nil, nil
end

-- Bone rest positions, matching make_cape_models.py
local CAPE = vector.new(0, 0, 0.0525)
local LEFT = vector.new(2.625, 0, 0.5775)
local RIGHT = vector.new(-2.625, 0, 0.60375)

local function pose(obj, bone, pos, x, y, z)
  obj:set_bone_override(bone, {
    position = {vec = pos, absolute = true},
    rotation = {vec = vector.new(math.rad(x), math.rad(y), math.rad(z)),
      absolute = true, interpolation = STEP * 1.5},
  })
end

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end

local function animate(player, state, now)
  local fwd, side, up = 0, 0, 0
  if not player:get_attach() then
    local v, yaw = player:get_velocity(), player:get_look_horizontal()
    fwd = v.z * math.cos(yaw) - v.x * math.sin(yaw)
    side = v.x * math.cos(yaw) + v.z * math.sin(yaw)
    up = v.y
  end
  local sneak = player:get_player_control().sneak
  local lift, spread, twist -- degrees
  if state.shape == "cape" then
    lift = 7 + clamp(fwd, 0, 12) * 9 + clamp(-up, 0, 20) * 5 +
      math.sin(now * 1.7) * 1.5 + (sneak and 12 or 0)
    lift = clamp(lift, 4, 130)
    if math.abs(fwd) + math.abs(side) > 1 then lift = lift + math.sin(now * 9) * 4 end
    spread, twist = clamp(side * 3, -15, 15), 0
  else
    if up < -OPEN_SPEED or gliding(player) then state.open = true
    elseif up > -OPEN_SPEED / 4 then state.open = false end
    if state.open then
      lift, spread, twist = 20 + math.sin(now * 5) * 3, 80, 0
    elseif sneak then
      lift, spread, twist = 40, 45, 5
    else
      lift, spread, twist = 15 + math.sin(now * 1.7) + clamp(fwd, 0, 8), 15, 0
    end
  end

  local c = state.cur or {lift, spread, twist}
  state.cur = c
  c[1] = c[1] + (lift - c[1]) * 0.45
  c[2] = c[2] + (spread - c[2]) * 0.45
  c[3] = c[3] + (twist - c[3]) * 0.45
  -- Don't send changes nobody can see
  local sent = state.sent
  if sent and math.abs(sent[1] - c[1]) + math.abs(sent[2] - c[2]) +
      math.abs(sent[3] - c[3]) < 0.4 then return end
  state.sent = {c[1], c[2], c[3]}
  if state.shape == "cape" then
    pose(state.obj, "Cape", CAPE, -c[1], 0, c[2])
  else
    pose(state.obj, "Wing_Left", LEFT, -c[1], c[3], c[2])
    pose(state.obj, "Wing_Right", RIGHT, -c[1], -c[3], -c[2])
  end
end

local timer, clock = 0, 0
core.register_globalstep(function(dtime)
  timer, clock = timer + dtime, clock + dtime
  if timer < STEP then return end
  timer = 0
  for name, state in pairs(states) do
    local player = core.get_player_by_name(name)
    if player then
      local want = shape(player, state)
      -- The item was already worn when this cape went on (or the player joined)
      if want and not state.painted and wears_item(player) then repaint(player) end
      state.painted = true
      if not want then
        drop(state)
      elseif not state.obj or not state.obj:is_valid() or state.shape ~= want
          or player:get_properties().mesh ~= state.mesh then
        -- First time, lost to /clearobjects, or the shape or player model changed
        spawn(player, state, want)
      end
      if state.obj then animate(player, state, clock) end
    end
  end
end)

local function take_off(player)
  local name = player:get_player_name()
  if states[name] then drop(states[name]) end
  states[name] = nil
  if wears_item(player) then repaint(player) end -- bring the game's wings back
  local meta = player:get_meta()
  meta:set_string("skinbox:cape", "")
  meta:set_string("skinbox:cape_mode", "")
end

local function wear(player, p, mode)
  local name = player:get_player_name()
  if states[name] then drop(states[name]) end
  -- Don't wear two at once if the separate capes mod is enabled as well
  local other = core.global_exists("capes") and rawget(_G, "capes")
  if other and other.clear then other.clear(player) end
  states[name] = {code = p.code, mode = mode}
  -- The new code may have no elytra where the old one did
  if wears_item(player) then repaint(player) end
  local meta = player:get_meta()
  meta:set_string("skinbox:cape", p.code)
  meta:set_string("skinbox:cape_mode", mode)
end

core.register_on_joinplayer(function(player)
  local meta = player:get_meta()
  local code = meta:get_string("skinbox:cape")
  if code == "" then return end
  local p = profile(code)
  if not p or removed[hash(p)] then return take_off(player) end
  local mode = meta:get_string("skinbox:cape_mode")
  -- The globalstep spawns it, once the game has set the player's model
  states[player:get_player_name()] = {code = code, mode = p[mode] and mode or "cape"}
end)

core.register_on_leaveplayer(function(player)
  local name = player:get_player_name()
  if states[name] then drop(states[name]) end
  states[name], drafts[name] = nil, nil
end)

--------------------------------------------------------------------------------
-- Library
--------------------------------------------------------------------------------

local function save() api.save("capes", capes) end

local function visible(id, name)
  local s = capes[id]
  return s and (not s.private or s.owner == name or is_mod(name))
end

local function favorites(player)
  return core.deserialize(player:get_meta():get_string("skinbox:favcape")) or {}
end

-- Returns the player's saved capes and everyone's
local function counts(name)
  local own, all = 0, 0
  for _, s in pairs(capes) do
    all = all + 1
    if s.owner == name then own = own + 1 end
  end
  return own, all
end

local show

local function remove(id, by_moderator)
  local gone = profile(capes[id].code)
  capes[id] = nil
  if not by_moderator or not gone then return save() end
  local mark = hash(gone)
  removed[mark] = true
  api.save("removed", removed)
  local function same(code)
    local p = profile(code or "")
    return p and hash(p) == mark
  end
  for other, entry in pairs(capes) do
    if same(entry.code) then capes[other] = nil end
  end
  save()
  for _, player in ipairs(core.get_connected_players()) do
    if same(player:get_meta():get_string("skinbox:cape")) then take_off(player) end
  end
  for name, d in pairs(drafts) do
    if same(d.code) then
      d.code, d.sel, d.name, d.desc, d.author = "", nil, "", "", nil
      if d.open then show(name, S("A moderator removed that cape.")) end
    end
  end
end

--------------------------------------------------------------------------------
-- Menu
--------------------------------------------------------------------------------

show = function(name, msg)
  local player = core.get_player_by_name(name)
  if not player then return end
  local d = drafts[name] or {}
  drafts[name] = d
  local fav, ids, rows = favorites(player), {}, {}
  local query = (d.search or ""):lower()
  for id, s in pairs(capes) do
    if visible(id, name) and (id .. "\n" .. s.author):lower():find(query, 1, true) then
      ids[#ids + 1] = id
    end
  end
  table.sort(ids, function(a, b)
    local x, y = fav[capes[a].uid], fav[capes[b].uid]
    if x ~= y then return x == true end
    if a:lower() ~= b:lower() then return a:lower() < b:lower() end
    return a < b
  end)
  local pages = math.max(1, math.ceil(#ids / PER_PAGE))
  d.page = math.max(1, math.min(d.page or 1, pages))
  d.ids = ids
  for row = 1, PER_PAGE do
    local i = (d.page - 1) * PER_PAGE + row
    local id = ids[i]
    if not id then break end
    local y = 1.7 + (row - 1) * 0.7
    local p = profile(capes[id].code)
    local label = (id == d.sel and "> " or "") .. (fav[capes[id].uid] and "* " or "") ..
      cut(id, 22) .. (capes[id].private and (" " .. S("(private)")) or "")
    rows[#rows + 1] = (p and "image[0.52," .. y .. ";0.41,0.65;" .. F(icon(p)) .. "]" or "") ..
      "button[1.15," .. y .. ";4.25,0.65;pick_" .. i .. ";" .. F(label) .. "]"
  end

  local s = visible(d.sel or "", name) and capes[d.sel]
  local info = s and (wrapped(cut(d.sel, 32)) .. "\n" ..
    S("By @1", wrapped(cut(s.author, 32))) .. "\n\n" .. wrapped(cut(s.desc, 120))) or ""
  local p = profile(d.code or "")
  local models = ""
  if p then
    local function model(y, id)
      return "model[5.8," .. y .. ";3.8,3.6;view_" .. id .. ";skinbox_" .. id .. ".b3d;" ..
        F(tex(p)) .. ";0,180;false;true;0,0]"
    end
    models = (p.cape and model(0.4, "cape") or "") .. (p.elytra and model(4.1, "elytra") or "")
  end

  local function button(x, y, w, id, label)
    return "button[" .. x .. "," .. y .. ";" .. w .. ",0.8;" .. id .. ";" .. F(label) .. "]"
  end
  -- Opens the picker page with its cape mode already chosen
  local picker = api.picker .. (api.picker:find("#", 1, true) and "" or "#cape")
  d.open = true
  core.show_formspec(name, "skinbox:capes", table.concat({
    "formspec_version[6]size[16,11.6]", api.tabs(2),
    "field[0.4,0.7;3.4,0.8;search;", F(S("Search")), ";", F(d.search or ""), "]",
    "field_close_on_enter[search;false]",
    button(3.9, 0.7, 1.5, "find", S("Find")),
    table.concat(rows),
    button(0.4, 7.4, 1, "prev", "<"), button(4.4, 7.4, 1, "next", ">"),
    "label[1.7,7.8;", F(S("Page @1 of @2", tostring(d.page), tostring(pages))), "]",
    button(0.4, 8.3, 5, "fav", S("Add or remove favorite")),
    "button_url[0.4,9.2;5,0.8;picker;", F(S("Open cape picker")), ";", F(picker), "]",
    models,
    "textarea[5.8,7.9;3.8,2.6;;;", F(info), "]",
    "field[10,0.7;5.6,0.8;name;", F(S("Cape name")), ";", F(d.name or ""), "]",
    "field[10,2;5.6,0.8;author;", F(S("Author")), ";", F(d.author or name), "]",
    "field[10,3.3;5.6,0.8;desc;", F(S("Description")), ";", F(d.desc or ""), "]",
    "textarea[10,4.6;5.6,2;code;", F(S("Cape code")), ";", F(d.code or ""), "]",
    "checkbox[10,6.95;private;", F(S("Private")), ";", tostring(d.private == true), "]",
    button(10, 7.4, 2.75, "wear_cape", S("Wear cape")),
    button(12.85, 7.4, 2.75, "wear_elytra", S("Wear elytra")),
    button(10, 8.3, 2.1, "preview", S("Preview")),
    button(12.2, 8.3, 3.4, "submit", S("Save to server")),
    button(10, 9.2, 2.1, "rename", S("Rename")),
    button(12.2, 9.2, 1.7, "delete", S("Delete")),
    button(14, 9.2, 1.6, "off", S("Take off")),
    "label[0.4,10.3;", F(S("1. Get your code")), "]",
    "label[0.4,10.75;", F(S("2. Paste the code")), "]",
    "label[0.4,11.2;", F(S("3. Press Wear cape or Wear elytra")), "]",
    "textarea[10,10.25;5.6,1.3;;;", F(msg or S("Or pick a saved cape.")), "]",
  }))
end
M.show = show

core.register_on_player_receive_fields(function(player, form, f)
  if form ~= "skinbox:capes" then return end
  local name = player:get_player_name()
  local d = drafts[name]
  if not d then return true end
  if f.quit and f.key_enter_field ~= "search" then d.open = false end
  for _, k in ipairs({"search", "name", "author", "desc", "code"}) do
    if f[k] then
      d[k] = k == "code" and f[k]:sub(1, MAX_CODE + 13) or cut(f[k], MAX_LENGTH[k])
    end
  end
  if f.private then
    d.private = f.private == "true"
    return true
  end
  if f.tabs == "1" then
    d.open = false
    api.show_skins(name)
    return true
  end

  local clicked
  for field in pairs(f) do
    clicked = clicked or tonumber(field:match("^pick_(%d+)$"))
  end
  local id = d.sel
  local s = id and visible(id, name) and capes[id]
  local owns = s and (s.owner == name or is_mod(name))
  local new = (d.name or ""):trim()

  if clicked then
    local pick = d.ids[clicked]
    local c = pick and visible(pick, name) and capes[pick]
    if c then
      d.sel, d.name, d.author, d.desc = pick, pick, c.author, c.desc
      d.code, d.private = c.code, c.private
      show(name)
    end
  elseif f.prev or f.next then
    d.page = (d.page or 1) + (f.next and 1 or -1)
    show(name)
  elseif f.find or f.key_enter_field == "search" then
    d.page = 1
    show(name)
  elseif f.preview then
    local _, err = profile(d.code or "")
    show(name, err)
  elseif f.fav then
    if s then
      local fav = favorites(player)
      fav[s.uid] = not fav[s.uid] or nil
      player:get_meta():set_string("skinbox:favcape", core.serialize(fav))
    end
    show(name)
  elseif f.wear_cape or f.wear_elytra then
    local mode = f.wear_cape and "cape" or "elytra"
    local p, err = profile(d.code or "")
    local listed = false
    for _, c in pairs(capes) do
      if p and c.code == p.code and not c.private then listed = true end
    end
    if not p then
      show(name, err)
    elseif removed[hash(p)] then
      show(name, S("A moderator removed that cape."))
    elseif blocked[name] and not listed then
      show(name, S("You can only wear listed capes."))
    elseif not p[mode] then
      show(name, mode == "cape" and S("That code has no cape in it.") or
        S("That code has no elytra in it."))
    else
      wear(player, p, mode)
      show(name, wears_item(player) and (p.elytra and
        S("Your elytra item now has this look.") or
        S("Saved. It shows once you take off the elytra item.")) or
        mode == "cape" and S("Cape on.") or S("Elytra on."))
    end
  elseif f.submit then
    local p, err = profile(d.code or "")
    local old = capes[new]
    local max = api.limit_for(name)
    local own, all = counts(name)
    -- Don't credit a new upload to whoever made the cape selected earlier
    local author = (d.author or ""):trim()
    if author == "" or (s and p and s.owner ~= name and author == s.author
        and p.code ~= s.code) then
      author = name
    end
    if not api.may_upload(name) then
      show(name, S("You are not allowed to upload capes."))
    elseif not p then
      show(name, err)
    elseif removed[hash(p)] and not is_mod(name) then
      show(name, S("A moderator removed that cape."))
    elseif new == "" then
      show(name, S("Give the cape a name."))
    elseif old and old.owner ~= name and not is_mod(name) then
      show(name, S("Someone else already uses that name."))
    elseif not old and api.max_total > 0 and all >= api.max_total then
      show(name, S("The server's cape list is full."))
    elseif not old and max and own >= max then
      show(name, S("You have reached your limit of @1 capes.", tostring(max)))
    else
      removed[hash(p)] = nil
      api.save("removed", removed)
      d.author = author
      capes[new] = {uid = old and old.uid or api.new_uid(), author = author,
        desc = d.desc or "", code = p.code, owner = old and old.owner or name,
        private = d.private or nil}
      save()
      d.sel = new
      show(name, S("Saved to the server."))
    end
  elseif f.rename then
    if not owns or not api.may_upload(name) then
      show(name, S("Select one of your own capes first."))
    elseif new == "" or capes[new] then
      show(name, S("Type an unused name, then press Rename."))
    else
      capes[new], capes[id] = s, nil
      save()
      d.sel = new
      show(name, S("Renamed."))
    end
  elseif f.delete then
    if not owns then
      show(name, S("Select one of your own capes first."))
    elseif d.confirm ~= id then
      d.confirm = id
      show(name, S("Press Delete again to remove @1.", id))
    else
      d.confirm, d.sel = nil, nil
      remove(id, s.owner ~= name)
      show(name, S("Deleted."))
    end
  elseif f.off then
    take_off(player)
    show(name, S("Taken off."))
  end
  return true
end)

return M
