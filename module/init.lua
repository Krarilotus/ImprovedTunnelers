--[[
  Improved Tunnelers

  Four separate changes to the tunneler, each switchable on its own:

  1. A tunnel that brings a wall down denies the ground around the hole to builders for a
     while, the same way an enemy unit standing there would. Nobody - the player, the AI -
     can drop a wall, a tower or anything else back into the gap until the dust settles.

  2. A tunnel whose target is already gone when it arrives does not collapse into bare
     earth any more. It looks for the next wall within reach and keeps digging.

  3. Tunnelers get the attack-here button every other soldier has, in the slot it sits in
     for them, and the dig tunnel button moves one slot along.

  4. Tunnelers obey the defensive and aggressive stances.

  How each of them works is written above the assembly it uses, in templates.lua. What
  follows here is where the module finds the game code it needs and what it does to it.

  Everything is located by pattern scan, so the module runs on both shipped executables
  (Stronghold Crusader.exe and Stronghold_Crusader_Extreme.exe) without a table of
  version-specific addresses: the patterns were checked against both, and every address
  that differs between them - globals, tables, the tunneler's own fields - is read out of
  the instruction that uses it rather than written down here.

  Each feature is independent: if the game code one of them needs cannot be found, that
  feature logs a warning and stays off while the rest carry on.
]]

local templates = require("templates")

---------------------------------------------------------------------------------------
-- What the game's code looks like where this module touches it
---------------------------------------------------------------------------------------

-- UpdateTunneler: the state machine for one tunneler, one tick. The pattern is its
-- prologue up to the two player counters it bumps, which is unique in both executables.
local AOB_UPDATE_TUNNELER =
  "51 8B 0D ? ? ? ? 8B C1 69 C0 90 04 00 00 53 55 0F BF A8 ? ? ? ? 56 57 8B FD 69 FF F4 "
  .. "39 00 00 BA 01 00 00 00 01 97 ? ? ? ? 01 97 ? ? ? ? 33 DB"

-- UnitsState::findTunnelTarget. Only used to read three things out of it: the
-- PathFindingState object, the tunnel target search and where that search leaves its
-- answer.

-- PathFindingState::isEnemyTooCloseUnk(player, x, y, range): "is one of this player's
-- enemies within range tiles of here". Every build denial check in the game, the
-- player's and the AI's, ends up here.
local AOB_ENEMY_TOO_CLOSE = "8B 54 24 08 ? ? ? ? 00 00 56 77 1E"

-- PathFindingState::algTunnelerFindTarget: the search a tunnel is aimed by.
local SEARCH_BUILDING_TEST = 0x23E            -- add edx, -0x4A; cmp edx, 2
local SEARCH_BUILDING_TEST_SIZE = 6
local SEARCH_ALLOW = 0x246                    -- ... and where it goes when the tile is fine
local SEARCH_SKIP = 0x2C4                     -- ... or when the neighbour is not usable
-- The map is 400 across; tiles on its very edge are never touched.
local MAP_LIMIT = 398

local SEARCH_TAKE_IT = 0x16F                  -- the three stores that say "this is it"
local SEARCH_TAKE_IT_SIZE = 9
local SEARCH_TAKE_IT_DONE = 0x178             -- ... and the return that follows them
local SEARCH_RESULT_TILE = 0x34               -- where those three stores put it
local SEARCH_RESULT_Y = 0x30
local SEARCH_RESULT_X = 0x2C
local SEARCH_ACCEPT = 0x1AE                   -- imul eax, eax, 0x32C, on the tile it reached
local SEARCH_ACCEPT_SIZE = 6
local SEARCH_ACCEPT_RETURN = 0x1B4            -- ... the game's own owner and team test
local SEARCH_SPREAD = 0x1CB                   -- ... or spreading past this tile instead
local SEARCH_DISTANCE_OPERAND = 0x1CF         -- how far the search had to dig to reach a tile
local SEARCH_STRIDE = 0x32C
local SEARCH_TYPE_OPERAND = 0x23A             -- movsx edx, word [edx + buildings + type]
local SEARCH_GUARDS = {
  [SEARCH_BUILDING_TEST] = { 0x83, 0xC2, 0xB6, 0x83, 0xFA, 0x02 },
  [SEARCH_TAKE_IT] = { 0x89, 0x6E, 0x34, 0x89, 0x7E, 0x30, 0x89, 0x56, 0x2C },
  [SEARCH_ACCEPT] = { 0x69, 0xC0, 0x2C, 0x03, 0x00, 0x00 },
  [SEARCH_ACCEPT_RETURN] = { 0x0F, 0xBF, 0x80 },
  [SEARCH_SPREAD] = { 0x0F, 0xBF, 0x04, 0x6D },
  [SEARCH_TYPE_OPERAND - 3] = { 0x0F, 0xBF, 0x92 },
}

-- Two reads of the team each player is on, next to each other: the game's own "are these
-- two players enemies" test.
local AOB_PLAYER_TEAMS = "8B 0C 85 ? ? ? ? 8B 44 24 30 3B 0C 85 ? ? ? ?"
local OFFSET_PLAYER_TEAMS = 3

-- The render function shared by the unit command buttons, and the two click handlers
-- behind them.
local AOB_RENDER_UNIT_BUTTONS = "8B 44 24 04 50 B9 ? ? ? ? E8 ? ? ? ? 85 C0 75 0B C7 05 ? ? ? ? ? 00 00 00"
local AOB_UNIT_BUTTON_CLICK = "57 33 FF 39 3D ? ? ? ? ? ? ? ? ? ? 39 3D ? ? ? ? ? ? ? ? ? ? A1 ? ? ? ?"
-- Found past its first nine bytes, which Custom Projectiles may redirect to its own handler.
local AOB_TOOLBAR_CLICK = "0F 85 ? ? ? ? 39 1D ? ? ? ? 0F 85 ? ? ? ? A1 ? ? ? ? 8B C8"

-- The game tick counter: mov ecx, [edi+0x998] / mov edx, [ticks] in updateUnits. The mask load
-- before it is patched by other modules.
local AOB_TICK_COUNTER = "8B 8F 98 09 00 00 8B 15 ? ? ? ?"

-- Offsets inside UpdateTunneler. The function is byte for byte the same in both
-- executables - only the addresses in its operands differ - so these hold for both.
local TUNNELER_CURRENT_UNIT_OPERAND = 0x03    -- mov ecx, [current unit]
local TUNNELER_OWNER_OPERAND = 0x14           -- movsx ebp, word [eax + units + owner]
local TUNNELER_TILE_FLAGS_OPERAND = 0xC0E     -- mov edi, [edx*4 + tile flags]
local TUNNELER_ARRIVED_HOOK = 0x7E6           -- tunnel has reached its target
local TUNNELER_ARRIVED_HOOK_SIZE = 5
local TUNNELER_COLLAPSE_DONE_HOOK = 0x954     -- the collapse has taken the building down
local TUNNELER_COLLAPSE_DONE_HOOK_SIZE = 5
local TUNNELER_FIND_TARGET_CALL = 0x66E       -- call findTunnelTarget
local TUNNELER_BUILDING_OPERAND = 0x4D3       -- movsx ecx, word [eax + buildings + y]
local TUNNELER_BUILDING_STRIDE = 0x4CA        -- imul eax, eax, 0x32C
local TUNNELER_LENGTH = 0x2000                -- as much of UpdateTunneler as this module
                                              -- ever reaches into, for checking an address
                                              -- read out of the game lands inside it
local TUNNELER_PATH_HOOK = 0x6D3              -- did the path to the new target lay?
local TUNNELER_PATH_HOOK_SIZE = 8
local TUNNELER_PATH_LAID = 0x6DB              -- ... it did
local TUNNELER_PATH_GIVE_UP = 0x92B           -- ... it did not, and the entrance is torn down
local TUNNELER_NO_TARGET_JUMP = 0x675         -- the six-byte je itself, two bytes past the
                                              -- test: where the game leaves off when its own
                                              -- search finds nothing, so the tunneler keeps
                                              -- its entrance and is asked again next tick
local TUNNELER_RESET_TILE_CALL = 0x916        -- call resetTileToDefaultState
local TUNNELER_COLLAPSE_HOOK = 0x8DD          -- the collapse takes down what it arrived under
local TUNNELER_COLLAPSE_HOOK_SIZE = 6
local TUNNELER_COLLAPSE_DONE = 0x91B          -- ... and carries on with the tunnel itself
local TUNNELER_BUILDING_TILE_OPERAND = 0x8E7  -- movzx ecx, word [eax*2 + building ids]
local TUNNELER_UNITS_STATE_OPERAND = 0x922    -- mov ecx, UnitsState
local TUNNELER_TUNNEL_DAMAGE_CALL = 0x926     -- call applyTunnelDamageAlongPathPlan
local TUNNELER_SET_DESTINATION_CALL = 0x6CE   -- call setDestinationForUnit
local TUNNELER_ALG_TARGET_Y_OPERAND = 0x6B5
local TUNNELER_ALG_TARGET_X_OPERAND = 0x6BB
local TUNNELER_TAIL = 0x1197                  -- pop edi/esi/ebp/ebx/ecx; ret
local TUNNELER_GATE_TOWER_OPERAND = 0xC50     -- mov ecx, [ecx*4 + is-gate-or-tower]

-- ... and the bytes expected at each of them, so a site another module has already
-- rewritten is noticed instead of patched blindly. A few of these are not patched or read
-- at all any more (the state 9 block) and are only here to confirm this really is the
-- tunneler's update function before anything is written to it.
local TUNNELER_GUARDS = {
  [0x00] = { 0x51, 0x8B, 0x0D },
  [TUNNELER_ARRIVED_HOOK] = { 0xA1 },
  [TUNNELER_PATH_HOOK] = { 0x85, 0xC0, 0x0F, 0x84 },
  [TUNNELER_NO_TARGET_JUMP - 2] = { 0x85, 0xC0, 0x0F, 0x84 },
  [TUNNELER_COLLAPSE_HOOK] = { 0x8B, 0x86 },
  [TUNNELER_RESET_TILE_CALL] = { 0xE8 },
  [TUNNELER_BUILDING_TILE_OPERAND - 4] = { 0x0F, 0xB7, 0x0C, 0x45 },
  [TUNNELER_OWNER_OPERAND - 3] = { 0x0F, 0xBF, 0xA8 },
  [TUNNELER_TILE_FLAGS_OPERAND - 3] = { 0x8B, 0x3C, 0x95 },
  [TUNNELER_UNITS_STATE_OPERAND - 1] = { 0xB9 },
  [TUNNELER_TUNNEL_DAMAGE_CALL] = { 0xE8 },
  [TUNNELER_SET_DESTINATION_CALL] = { 0xE8 },
  [TUNNELER_ALG_TARGET_Y_OPERAND - 2] = { 0x8B, 0x0D },
  [TUNNELER_ALG_TARGET_X_OPERAND - 2] = { 0x8B, 0x15 },
  [TUNNELER_COLLAPSE_DONE_HOOK] = { 0xA1 },
  [TUNNELER_FIND_TARGET_CALL] = { 0xE8 },
  [TUNNELER_GATE_TOWER_OPERAND - 3] = { 0x8B, 0x0C, 0x8D },
  [TUNNELER_BUILDING_OPERAND - 3] = { 0x0F, 0xBF, 0x88 },
  [TUNNELER_BUILDING_STRIDE] = { 0x69, 0xC0, 0x2C, 0x03, 0x00, 0x00 },
  [TUNNELER_TAIL] = { 0x5F, 0x5E, 0x5D, 0x5B, 0x59, 0xC3 },
}

-- Offsets inside applyTunnelDamageAlongPathPlan, the walk the game does over a finished
-- tunnel: for each tile it either lowers the ground the dig raised or damages what stands
-- on it, and then tells the path layer the tile has changed.
local DAMAGE_WALK_LIVE_HEIGHT_OPERAND = 0x5B  -- cmp byte [esi + live height map], 0x10
local DAMAGE_WALK_BASE_HEIGHT_OPERAND = 0x64  -- ... and the height the map itself gives it
local TERRAIN = { brushCall = 0x75, zeroHeight = 0x7A, heightHook = 0x51, pathUpdate = 0x79,
  nextTile = 0x89, walkHook = 0x41, cleanupBranch = 0x6B }
local DAMAGE_WALK_PATH_STATE_OPERAND = 0xA5   -- mov ecx, PathFindingState
local DAMAGE_WALK_DAMAGE_CALL = 0x9B          -- call processDamageToBuilding
local DAMAGE_WALK_DAMAGE_CALL_SIZE = 5
local DAMAGE_WALK_UPDATE_CALL = 0xA9          -- call updateWalkAndPathLayer
local DAMAGE_WALK_UPDATE_CALL_SIZE = 5
local DAMAGE_WALK_TILE_MAP_OPERAND = 0x97     -- mov ecx, TileMapState
local DAMAGE_WALK_X_DELTAS_OPERAND = 0xD7
local DAMAGE_WALK_Y_DELTAS_OPERAND = 0xE1
local DAMAGE_WALK_DIRECTIONS_OPERAND = 0xE8
local DAMAGE_WALK_GUARDS = {
  [TERRAIN.walkHook] = { 0xF7, 0x04, 0xB5 },
  [0x48] = { 0x81, 0x00, 0x00, 0x20, 0x75, 0x64 },
  [0x6B] = { 0x6A, 0xFE, 0x57, 0x55, 0x56, 0xB9 },
  [TERRAIN.brushCall] = { 0xE8 },
  [TERRAIN.zeroHeight] = { 0xC6, 0x86 },
  [0x80] = { 0x00, 0xEB, 0x1D },
  [0xA0] = { 0x57, 0x55, 0x6A, 0x01, 0xB9 },
  [DAMAGE_WALK_LIVE_HEIGHT_OPERAND - 2] = { 0x80, 0xBE },
  [DAMAGE_WALK_BASE_HEIGHT_OPERAND - 2] = { 0x80, 0xBE },
  [DAMAGE_WALK_PATH_STATE_OPERAND - 1] = { 0xB9 },
  [DAMAGE_WALK_DAMAGE_CALL] = { 0xE8 },
  [DAMAGE_WALK_UPDATE_CALL] = { 0xE8 },
  [DAMAGE_WALK_TILE_MAP_OPERAND - 1] = { 0xB9 },
  [DAMAGE_WALK_X_DELTAS_OPERAND - 3] = { 0x03, 0x2C, 0xC5 },
  [DAMAGE_WALK_Y_DELTAS_OPERAND - 3] = { 0x03, 0x3C, 0xC5 },
  [DAMAGE_WALK_DIRECTIONS_OPERAND - 3] = { 0x03, 0x34, 0x95 },
}

-- Native nine-tile brush, reached through the verified collapse caller. Member
-- offsets are identical in the supported SHC and Extreme layouts, not addresses.
TERRAIN.guards = {
  [0x00] = { 0x53, 0x8B, 0x5C, 0x24, 0x10, 0x55, 0x8B, 0x6C, 0x24, 0x0C, 0x56, 0x57, 0x8B, 0xF1 },
  [0x1D] = { 0x6A, 0x00, 0x8B, 0xCE, 0xE8 },
  [0x26] = { 0x8B, 0x44, 0x24, 0x14, 0x8B, 0x8C, 0x86, 0x60, 0x51, 0x16, 0x00 },
  [0x31] = { 0xF7, 0xC1, 0x00, 0x05, 0x00, 0x10, 0x75, 0x50 },
  [0x39] = { 0x66, 0x83, 0xBC, 0x46, 0xB0, 0x29, 0x20, 0x00, 0x00, 0x75, 0x45 },
  [0x44] = { 0xF6, 0xC1, 0xB1, 0x75, 0x40, 0xF7, 0xC1, 0x00, 0x00, 0x30, 0x60, 0x75, 0x38 },
  [TERRAIN.heightHook] = { 0x8A, 0x8C, 0x30, 0x30, 0xFA, 0x29, 0x00, 0x80, 0xF9, 0x10 },
  [0x5D] = { 0x80, 0xBC, 0x30, 0x40, 0x34, 0x2B, 0x00, 0x10 },
  [TERRAIN.pathUpdate] = { 0x50, 0x8B, 0x44, 0x24, 0x20, 0x50, 0xB9 },
  [0x84] = { 0xE8 },
  [TERRAIN.nextTile] = { 0x83, 0xC7, 0x01, 0x83, 0xFF, 0x09, 0x0F, 0x8C },
  [0x95] = { 0x8B, 0x4C, 0x24, 0x1C, 0x8B, 0x54, 0x24, 0x18, 0x51, 0x52, 0x6A, 0x05, 0xB9 },
  [0xA6] = { 0xE8 },
  [0xAB] = { 0x5F, 0x5E, 0x5D, 0x5B, 0xC2, 0x10, 0x00 },
}

-- Offsets inside processDamageToBuilding, the game's own damage, where it sorts the tile
-- it has been handed: a building one way, a tile with the wall bit into the wall loop, and
-- anything else straight back out again having done nothing at all. Both executables have
-- the function byte for byte the same; only the addresses in its operands differ.
local DAMAGE_WALL_TEST = 0x5E                 -- test eax, 0x100 - is a wall standing here?
local DAMAGE_WALL_TEST_SIZE = 5
local DAMAGE_WALL_CARRY_ON = 0x69             -- ... there is: on into the wall loop
local DAMAGE_NOTHING = 0xA6C                  -- ... there is not: out, having done nothing
local DAMAGE_GUARDS = {
  [DAMAGE_WALL_TEST] = { 0xA9, 0x00, 0x01, 0x00, 0x00 },
  [DAMAGE_WALL_TEST + DAMAGE_WALL_TEST_SIZE] = { 0x0F, 0x84 },
  [DAMAGE_WALL_CARRY_ON] = { 0xA8, 0x02 },
}

-- Offsets inside findTunnelTarget. Nothing is written there; it is read for the three
-- addresses the game's own target search works through - the path finding state it is
-- called on, the result it sets, and the search itself.
local ROW_TABLE_OPERAND = 0xFA                -- inside setDestinationForUnit
local ROW_TABLE_GUARD_OFFSET = 0xF7
local FIND_PATH_STATE_OPERAND = 0xB5
local FIND_SEARCH_CALL = 0xB9
local FIND_RESULT_OPERAND = 0xC0
local FIND_GUARDS = {
  [0x0B] = { 0x8B, 0x86 },                    -- mov eax, [esi + the entrance's search counter]
  [FIND_PATH_STATE_OPERAND - 1] = { 0xB9 },
  [FIND_SEARCH_CALL] = { 0xE8 },
  [FIND_RESULT_OPERAND - 2] = { 0x83, 0x3D },
}

-- The game's pass over its units, which runs once a tick. The module's collapse queue is
-- worked through at the front of it, so a tunnel keeps falling in whether or not the
-- tunneler that dug it is still alive. Three instructions are replayed.
local AOB_UPDATE_UNITS = "53 55 0F BF 2D ? ? ? ? 81 E5 0F 00 00 80 56 57 8B F1"
local TICK_HOOK = 0x00
local TICK_HOOK_SIZE = 9
local TICK_RNG_OPERAND = 0x05
local TICK_GUARDS = {
  [0x00] = { 0x53, 0x55, 0x0F, 0xBF, 0x2D },
  [0x09] = { 0x81, 0xE5, 0x0F, 0x00, 0x00, 0x80 },
}

-- How many tiles of tunnel the queue holds, and where a tunneler keeps the tunnel it dug.
local QUEUE_MAX = 512
local UNIT_PATH_PLAN = 0xFE                   -- two steps to the byte
local UNIT_LADDER_X = 0xCC                    -- where the tunnel started
local UNIT_LADDER_Y = 0xCE
local UNIT_PREVIOUS_TILE = 0xDC

-- The game's own "is this unit worth aiming at" test, asked by every unit's update before
-- it shoots at or charges at somebody. Two instructions are replayed, so the hook is ten
-- bytes wide.

local AOB_WORTH_AIMING_AT =
  "8B 44 24 04 69 C0 90 04 00 00 0F B7 84 08 ? ? ? ? 66 3D 6F 00"
local AIM_HOOK = 0x00
local AIM_HOOK_SIZE = 10
local AIM_GUARDS = {
  [0x0A] = { 0x0F, 0xB7, 0x84, 0x08 },
  [0x12] = { 0x66, 0x3D, 0x6F, 0x00 },
}

-- The player's keep lookup, including the following troop-role case to distinguish
-- it from the otherwise identical lookup in the second native function.
local AOB_KEEP_OF_PLAYER =
  "66 83 B8 ? ? ? ? 02 74 ? 69 ED F4 39 00 00 8B AD ? ? ? ? "
  .. "85 ED 75 ? 5F 5D 33 C0 5B 59 C2 0C 00 8B C5 69 C0 2C 03 00 00 "
  .. "0F BF 88 ? ? ? ? 89 8B 28 E0 18 00 0F BF 90 ? ? ? ? "
  .. "5F 5D 89 93 2C E0 18 00 B8 01 00 00 00 5B 59 C2 0C 00 83 FA 06"
local AOB_CAMPGROUND_OF_PLAYER = "8B 44 24 04 69 C0 F4 39 00 00 8B 80 ? ? ? ? 85 C0 7F"
local CAMP_IDS_OPERAND = 0x0C
local CAMP_GUARDS = {
  [0x00] = { 0x8B, 0x44, 0x24, 0x04, 0x69, 0xC0, 0xF4, 0x39, 0x00, 0x00 },
  [CAMP_IDS_OPERAND - 2] = { 0x8B, 0x80 },
}
local KEEP_IDS_OPERAND = 0x12
local PLAYER_COUNT = 8                        -- the lords a map can hold, numbered from 1
local PLAYER_STRIDE = 0x39F4
local KEEP_GUARDS = {
  [0x0A] = { 0x69, 0xED, 0xF4, 0x39, 0x00, 0x00 },
  [KEEP_IDS_OPERAND - 2] = { 0x8B, 0xAD },
}

-- Where the placement handler puts its refusal on screen: push 0x1770 (how long to show
-- it), the entry number in EAX, and text group 0x4D. Identical in both executables.
local AOB_PLACEMENT_MESSAGE =
  "3B C5 74 2C 68 70 17 00 00 6A 64 55 50 6A 4D 53 B9 ? ? ? ? E8 ? ? ? ? A1 ? ? ? ?"
local MESSAGE_HOOK = 0x04
local MESSAGE_HOOK_SIZE = 5
local MESSAGE_GUARDS = {
  [MESSAGE_HOOK] = { 0x68, 0x70, 0x17, 0x00, 0x00 },
  [MESSAGE_HOOK + 8] = { 0x50, 0x6A, 0x4D },
}

-- The text group the placement messages live in, and the entry this module writes its own
-- line into - well past anything the game itself asks for in that group. Writing it needs
-- the textResourceModifier module, which is what lets anything change the game's strings;
-- without it the denial simply keeps the game's own "enemy units are too close" refusal.
local MESSAGE_GROUP = 0x4D
local MESSAGE_ENTRY = 250

-- Offsets inside isEnemyTooCloseUnk. The hook sits after the coordinates have been
-- checked, so the zone test never runs on coordinates the game would have thrown out.
local ENEMY_HOOK = 0x31
local ENEMY_HOOK_SIZE = 5
local ENEMY_GUARDS = {
  [ENEMY_HOOK] = { 0x8B, 0x44, 0x24, 0x14, 0x53 },
}

-- Offsets inside the unit command button render function.
local RENDER_INACTIVE_OPERAND = 0x2E          -- mov [button inactive], 1
local RENDER_GAME_MODE_OPERAND = 0x7B         -- cmp [GameMode2], esi
local RENDER_BUILD_SLOT_HOOK = 0x8F           -- cmp [engineer selected], edi
local RENDER_BUILD_SLOT_HOOK_SIZE = 6
local RENDER_ENGINEER_OPERAND = 0x91
local RENDER_UNITS_STATE_OPERAND = 0x9C
local RENDER_BUTTON_CALL = 0xD3
local RENDER_RETURN = 0xDE                    -- pop edi; pop esi; ret
local RENDER_TUNNELER_BRANCH = 0x249          -- je past the tunneler branch
local RENDER_TUNNELERS_ONLY_CALL = 0x242
local RENDER_PICTURE_OPERAND = 0x24D
local RENDER_HELP_TEXT_OPERAND = 0x257
local RENDER_GUARDS = {
  [RENDER_INACTIVE_OPERAND - 2] = { 0x89, 0x3D },
  [RENDER_GAME_MODE_OPERAND - 2] = { 0x39, 0x35 },
  [RENDER_BUILD_SLOT_HOOK] = { 0x39, 0x3D },
  [RENDER_UNITS_STATE_OPERAND - 1] = { 0xB9 },
  [RENDER_BUTTON_CALL] = { 0xE8 },
  [RENDER_RETURN] = { 0x5F, 0x5E, 0xC3 },
  [RENDER_TUNNELER_BRANCH] = { 0x74, 0x22 },
  [RENDER_TUNNELERS_ONLY_CALL] = { 0xE8 },
  [RENDER_PICTURE_OPERAND - 2] = { 0xC7, 0x05 },
  [RENDER_HELP_TEXT_OPERAND - 2] = { 0xC7, 0x05 },
}

-- Offsets inside the two click handlers.
local CLICK_TUNNELER_BRANCH = 0x127           -- je past the tunneler branch
local CLICK_GUARD = { 0x74, 0x0F }
local TOOLBAR_HOOK_SIZE = 9                   -- push ebx; xor ebx, ebx; cmp [sync], ebx
local TOOLBAR_START = -TOOLBAR_HOOK_SIZE
local TOOLBAR_SYNC_OPERAND = 0x05
local TOOLBAR_GUARD = { 0x53, 0x33, 0xDB, 0x39, 0x1D }

---------------------------------------------------------------------------------------
-- Game constants
---------------------------------------------------------------------------------------

local UNIT_SIZE = 0x490

-- Unit fields, as offsets from the start of a unit.
local UNIT_OWNER = 0x96
local UNIT_X = 0xC4
local UNIT_Y = 0xC6
local UNIT_TILE = 0xD4
local UNIT_UID = 0x98
local UNIT_STATE = 0x2C0
local UNIT_LOOKING_AROUND = 0x3FC             -- the flag soldiers set when free to react
local UNIT_TYPE = 0x8E
local UNIT_LOGICAL_STATE = 0x8C               -- 2 = alive and in the world
local UNIT_DYING = 0x2A0
local UNIT_DEST_X = 0xC8                      -- where a tunnel is being dug to
local UNIT_DEST_Y = 0xCA
local UNIT_DEST_TILE = 0xD8                   -- ... as a tile, which is what the maps want
local UNIT_PATH_INDEX = 0xFA                  -- how far along its tunnel it has got
local UNIT_PATH_LENGTH = 0xFC                 -- ... and how long the whole tunnel is
local UNIT_MOVE_STATUS = 0xF6                 -- 0 arrived, 1 waiting, 2 on its way
local UNIT_SIEGE_TARGET = 0x432               -- the player this tunneler was sent against
local UNIT_WORKPLACE = 0x338                  -- the tunnel entrance this tunneler built
local UNIT_SELECTABLE = 0x2A4                 -- 0 = the mouse and the tribes pass it by
local BUILDING_X = 0xEE                       -- where a building stands
local BUILDING_Y = 0xF0
local BUILDING_TYPE = 0xD2                    -- what kind of building it is
local BUILDING_SOME_X = 0x260                 -- ... and where its tunnel search starts
local BUILDING_SOME_Y = 0x262

-- What the scan below is looking for: a living tunneler of the same player, digging.
local UNIT_TYPE_TUNNELER = 5
local UNIT_LOGICAL_ALIVE = 2
local UNIT_STATE_DIGGING = 3

-- Building types are well under this; the game's gate-or-tower table is zero everywhere
-- above the highest real type, so the limit is only there to keep the read in range.
local BUILDING_TYPE_LIMIT = 127

-- The three keep types, from the game's own table of per-type update functions: 40 a manor
-- house, 41 a stone keep, 42 a stronghold. A tunnel is never dug underneath one.
local KEEP_FIRST_TYPE = 40
local KEEP_TYPE_SPAN = 2

-- Everything the game counts as castle rather than town, by building type, read off its own
-- per-type update table and checked against the names the rebalancer uses: 40 to 44 the
-- keeps, 45 to 49 the two gatehouses, the wood and postern gates and the drawbridge, 60 and
-- 61 a further gatehouse and tower, 71 to 73 the keep doors, 74 to 78 the five towers.
-- Walls and stairs are not buildings at all - they live in the map's flag layer - so they
-- are recognised by that flag instead.
local FORTIFIED_TYPES = {
  40, 41, 42, 43, 44,
  45, 46, 47, 48, 49,
  60, 61,
  71, 72, 73,
  74, 75, 76, 77, 78,
}

-- What the unmodified game takes off whatever stands on a tile a collapsing tunnel ran
-- under. A fortification is never shaken for more than this.
local TUNNEL_DAMAGE = 5

-- How far a tunnel's search may reach, in tiles, when it looks for its line or for its next
-- target. The game's own first search widens to 80 and stops there, which is also where
-- this starts: "the tunnels that can reach the spot" is the tunnels the game itself would
-- let dig that far.
local DEFAULT_SEARCH_RANGE = 80
local VANILLA_RANGE = 80

-- A unit's path plan holds 400 bytes of four-bit steps. A tunnel that is sent on keeps the
-- whole of what it has dug in front of the new leg, so this is how long a tunnel can get.
local PLAN_STEPS = 800
local PLAN_BYTES = 400

-- The lines a player's tunnels gather on: four to a player, 16 bytes each - the target's
-- tile, x and y, and the tick the line was last used.
local LINE_BLOCK = 64

-- ... and how long a line is kept with nobody using it: long enough for any pause in a siege,
-- short enough that a line from a game played before a load is not waiting in the next one.
local LINE_LIFETIME_SECONDS = 600

-- A line's route to the enemy's campfire: its path, tile by tile, and the fortifications on
-- it, both breach first, behind a 16 byte head. The search that lays it out may reach as
-- far, in steps, as the campfire is plus ROUTE_SLACK for the way round the keep, but never
-- further than ROUTE_REACH; the route ends at the campfire's tile or the nearest tile to it
-- within END_RADIUS that the search reached.
local ROUTE = {
  entries = 24,
  slack = 40,
  reach = 160,
  endRadius = 12,
  found = 64,                                 -- how many the walk may find before it keeps
                                              -- only those nearest the breach
  pathMax = 192,                              -- tiles of path: more than the reach, always
  searchNumberLimit = 0x7D00,                 -- where the game's search counter wraps
}
ROUTE.pathOffset = 16 + ROUTE.entries * 16

-- How long a fortification on a route stays spoken for once a tunnel has been sent at it:
-- long enough for the tunnel to get there and bring it down. A target the game refused to
-- lay a path to is set aside for longer; the spot the refused tunnel stood on is left
-- alone a moment, every tunnel arriving there waiting instead of searching.
ROUTE.claimSeconds = 30
ROUTE.refusedSeconds = 60
ROUTE.destinationArea = 0x164                 -- in setDestinationForUnit: movsx edx, word [eax*2 + areas]
ROUTE.mapTiles = 80400                        -- tiles on a map, both executables
ROUTE.waitSeconds = 2
ROUTE.stepSeconds = 2                         -- how long a half-done retarget is kept
ROUTE.refused = 8                             -- targets set aside at a time
ROUTE.size = ROUTE.pathOffset + ROUTE.pathMax * 4
-- Where traceAndCommitPathPlan finds no way back and goes on to rebuild the whole map.
ROUTE.stopwatchFloor = 90000                  -- a tick this long (x1024 cycles, ~25 ms) is worth a line
ROUTE.stopwatchCap = 0x0FFFFFFF               -- longer ticks count as this long (x1024 cycles, ~90 s)
ROUTE.travelHook = 0x7E0                      -- je: not at its destination yet
ROUTE.raids = {
  tribeAob = "56 57 8B 7C 24 10 33 C0 69 FF 90 04 00 00 0F BF 97 ? ? ? ? 8B 0C 85 ? ? ? ? 3B D1",
  tribeHook = 0x0E,               -- movsx edx, word [edi+unitType]
  changeInto = 0x20,              -- movsx esi, word [edi+unitTypeToChangeInto]
  guildAob = "85 C0 0F 84 ? ? ? ? 83 FB 1E 6A 00 55 50 75",
  guildNext = 0xAD,               -- the recruiting loop's "next unit"
  maceman = 26,
}
-- The unit type an AI raid takes a unit type for: a tunneller joins as a maceman would.
function ROUTE.raids.role(unitType)
  if unitType == UNIT_TYPE_TUNNELER then return ROUTE.raids.maceman end
end
ROUTE.raids.guildGuards = { [ROUTE.raids.guildNext] = { 0x8B, 0x44, 0x24, 0x28, 0x83, 0xC0, 0x01 } }
ROUTE.raids.tribeGuards = { [ROUTE.raids.changeInto] = { 0x0F, 0xBF, 0xB7 } }
ROUTE.traceFailed = {
  aob = "8B 7C 24 10 83 47 78 01 8B CF C7 87 ? ? ? ? 00 00 00 00 E8",
  hookSize = 8,
  planLengthOperand = 0x0C,     -- mov [edi+planLength], 0
  done = 0x39,                  -- pop ebp / pop ebx / pop esi / pop edi / ret
}
ROUTE.traceFailed.guards = { [ROUTE.traceFailed.done] = { 0x5D, 0x5B, 0x5E, 0x5F } }

-- The diagnostics' watch on digging tunnellers (tunnel_watch). UpdateTunneler's
-- `add [edi + playerData + 0x53C], edx` (armySize, edi = owner * 0x39F4) gives the player
-- data, which holds the AI's attack state at +0x2BA4 - the same layout in both exes.
ROUTE.watch = {
  units = 10000,                -- unit slots kept (the larger exe has 10000)
  armyOperand = 0x29,
  armySize = 0x53C,
  aiState = 0x2BA4,
  playerStride = 0x39F4,
  buildingLogical = 0xD0,       -- 2 while the building stands
  buildingUnit = 0x110,         -- a tunnel entrance's tunneller
}
-- A player's lord, in the same player data: his unit, and that unit's uid.
ROUTE.lord, ROUTE.lordUid = 0x21F8, 0x21FC
ROUTE.watch.guards = { [ROUTE.watch.armyOperand - 2] = { 0x01, 0x97 } }

-- A tunnel sent at its line's target searches no further than the target's own distance
-- in steps plus this: room to go round a keep, without paying for a spread to the edge of
-- the range when the target turns out to be unreachable.
ROUTE.pinSlack = 24

-- Inside the target search: its read of the flag map (which search last reached a tile),
-- and of the wall owner layer. (Kept in the one table: the module's main chunk is close to
-- Lua's ceiling of two hundred locals.)
ROUTE.flagMapOperand = 0x1F8
ROUTE.wallOwnerOperand = 0x146
ROUTE.framesHook = 0x849                      -- state 4, frames 60-64: movsx eax, [esi+owner]
ROUTE.areaCall = 0x870                        -- ... the first, on the 3 x 3 tiles around
ROUTE.areaInner = 0x20                        -- in what it calls: the call of the real one
ROUTE.areaTile = 0x72                         -- ... which has the next tile here, in ESI
ROUTE.areaNext = 0x849                        -- ... and goes on to the one after it here
ROUTE.framesDone = 0x8AD                      -- ... past both hits
ROUTE.guards = {
  [0x1F4] = { 0x0F, 0xBF, 0x14, 0x45 },
  [0x143] = { 0x0F, 0xB6, 0x85 },
  [0x1FC] = { 0x3B, 0x56, 0x04 },                  -- cmp edx, [esi+4]: the search's number
}
ROUTE.buildingOwner = 0xD6                    -- who a building belongs to
-- processDamageFromKillingPit(unitIndex), the one place a killing pit catches a unit: called
-- from processUnitMove for every unit that steps onto a new tile. The hook replaces its
-- first two instructions (push esi; mov esi, [esp+8]) and leaves ECX - BuildingsState - alone.
ROUTE.killingPit = "56 8B 74 24 08 69 F6 90 04 00 00 8B 86 ? ? ? ? 0F BF 04 45 ? ? ? ? 33 D2 3B C2"
ROUTE.killingPitHook = 5
ROUTE.strikeMax = 16                          -- entrances that can fall in one tick
ROUTE.tunnelType = 50                         -- BT_TUNNEL, a tunnel's entrance building
ROUTE.groundDone = 4                          -- queue entry flag: its ground is back
ROUTE.walkEntryGuard = { [0x00] = { 0x51, 0x53, 0x8B, 0x5C, 0x24, 0x0C } }
ROUTE.collapseSpeedMax = 4000                 -- tiles a second the collapse may reach; a
                                              -- hundred a tick at normal speed
ROUTE.findCounterOperand = 0x0D               -- in findTunnelTarget: the entrance's search
                                              -- counter, the attempt it is on

-- findTunnelTarget hands the search a reach that grows with the entrance's attempts:
-- 20, 20, 40, 40, then 80 tiles. Every tunnel on the map, the player's and the AI's, comes
-- through these five constants, so writing them caps how far any tunnel can be dug.
ROUTE.findTarget = "56 8B 74 24 08 69 F6 2C 03 00 00 8B 86 ? ? ? ? 85 C0 0F 8C ? ? ? ? 7F 07 B9 14 00 00 00"
ROUTE.reaches = { [0x1B] = 0x14, [0x27] = 0x14, [0x33] = 0x28, [0x3F] = 0x28, [0x54] = 0x50 }
-- UpdateTunnel, the entrance building, in its state 9 branch, and what is used of it.
ROUTE.entrance = "66 83 FA 09 74 26 66 89 B8 ? ? ? ? 66 C7 80 ? ? ? ? 01 00 0F BF 88 ? ? ? ? 0F BE 91"
ROUTE.entranceHook = 0x47                     -- the animation is over: 7 bytes
ROUTE.entranceFrame = 0x4E                    -- mov [eax + frame], di
ROUTE.entranceOut = 0xB4                      -- pop edi; ret
ROUTE.need = { hook = 0x4AD, buildings = 0x61D, noRubble = 0x622, destroy = 0x62C, humans = 0xD1A }
ROUTE.need.guards = {
  [ROUTE.need.hook] = { 0x66, 0x89, 0x9E },
  [ROUTE.need.buildings] = { 0xB9 },
  [ROUTE.need.noRubble] = { 0xC7, 0x05 },
  [ROUTE.need.destroy] = { 0xE8 },
  [ROUTE.need.humans] = { 0x83, 0x3C, 0x8D },
}

-- The build cursor's own placement check: the arguments, the call, and the reload of the
-- command after it, which the hook replaces.
ROUTE.placeCheck = "50 56 52 51 8B 0D ? ? ? ? 51 B9 ? ? ? ? E8 ? ? ? ? 8B 35 ? ? ? ? 8B 3D"
ROUTE.placeMessage = MESSAGE_ENTRY + 1        -- the refusal's line, beside the breach's own
ROUTE.digRange = 80                           -- the reach in use (digging.range)

-- acquireShootTarget's scan over the enemy list, the one every ranged unit without an order
-- runs - mangonels included, which never ask the worth-aiming-at test. The hook replaces the
-- unit type read and the add after it (11 bytes); the jne at +0x0E leads to "next enemy".
ROUTE.enemyScan = "66 83 BC 33 ? ? ? ? 00 B9 06 00 00 00 0F 85 ? ? ? ? 8B AC 33 ? ? ? ? "
  .. "3B 2C 90 0F 85 ? ? ? ? 0F BF 84 33 ? ? ? ? 83 C0 D4 83 F8 1D"
ROUTE.enemyScanHook = 0x24
ROUTE.enemyScanHookSize = 11
ROUTE.enemyScanNext = 0x0E

-- How close two collapses have to be to count as the same breach, so the second one adds
-- its time to the first zone instead of taking a second one.
local DENIAL_STACK_RADIUS = 2

-- The map's per-tile flag word. A wall is 0x100, a crenellation 0x200 and stairs 0x800 -
-- the three the game's own destroyWall clears together, and the three this module treats
-- alike: a tunnel may be aimed at any of them, a collapse takes any of them away, and the
-- ground under them is never touched, since for a wall that height is its strength.
local WALL_FAMILY_FLAGS = 0x100 | 0x200 | 0x800

-- The same flag word's stockpile bit. The game marks a stockpile's whole footprint with it
-- and with the wall bit (clearStockpileFootprintTiles takes the two away together), which
-- makes a stockpile look like a stretch of wall to anything that only asks for the wall
-- bit - but it cannot be damaged. Tunnels are never aimed at it, never collapse under it,
-- and a route to the campfire running beneath it is not blocked by it. (In ROUTE, not a
-- local of its own: the main chunk is at Lua's ceiling of two hundred locals.)
ROUTE.stockpileFlag = 0x2

-- ... and the two of them the game's own damage routine does not sort into its wall loop
-- by itself, so that a tunnel could never do anything but take them away outright.
local STAIR_FAMILY_FLAGS = 0x200 | 0x800

-- Inside the target search: the test that asks whether a wall stands on the tile it has
-- reached. Widening that one constant is what lets a tunnel be aimed at stairs and
-- crenellations as well.
local SEARCH_WALL_TEST_OPERAND = 0x131
local SEARCH_WALL_TEST_GUARD = { [0x130] = { 0xA9, 0x00, 0x01, 0x00, 0x00 } }
local TILE_WALL_FLAG = 0x100

-- Picture and help text the vanilla dig tunnel button uses, taken from the branch this
-- module moves out of the attack-here slot.
local TUNNEL_PICTURE = 0xDA
local TUNNEL_HELP_TEXT = 0xC9

-- Menu command ids: what the engineer's build button sends, and what the dig tunnel
-- button sends.
local ENGINEER_BUILD_COMMAND = 291
local TUNNEL_COMMAND = 0x42

-- The game's logic runs at the game speed setting in ticks per second, and that setting
-- is 40 by default. Durations are given in seconds and turned into ticks with that, so a
-- denial lasts the same number of game ticks whatever speed the game is running at, which
-- is what keeps it identical on every machine in a multiplayer game.
local TICKS_PER_SECOND = 40

-- Denial zones: plenty for any siege, and small enough that walking the list costs
-- nothing. Each is 16 bytes: x, y, owner, expiry tick.
local ZONE_COUNT = 32
local ZONE_SIZE = 16

-- Tunnel records, a ring of {unit uid, times sent on, its line, spare}. A uid pushed out of
-- the ring only means that tunneler starts its count over and has no line to follow.
local RECORD_COUNT = 64
local RECORD_SIZE = 16

-- Layout of the module's own control block. Whatever did not change keeps the offset it
-- always had.
local C = {}                                  -- the module's own control block
C.DENIAL_ENABLED = 0x00
C.DENIAL_DURATION = 0x04
C.RETARGET_ENABLED = 0x08
C.RETARGET_RANGE = 0x0C
C.RETARGET_MAX = 0x10             -- how often one tunnel may be sent on
C.UI_ENABLED = 0x14
C.STANCE_ENABLED = 0x18
C.RAIDS_ENABLED = 0x1C            -- AI raids may include tunnellers
C.TARGETS_ENABLED = 0x20
C.DIAGNOSTICS = 0x24
C.LAST_TICK = 0x28                -- the tick the zones were last looked at
C.LAST_REPORT_TICK = 0x2C         -- the build check reports at most once a second
C.SCRATCH = 0x30
C.RING_CURSOR = 0x34              -- the next entry of the tunnel records to hand out
C.REPORT = 0x48                   -- ten dwords the hooks fill in before logging
C.MINE = 0x70                     -- the last refusal was this module's own
C.MINE_TICK = 0x74                -- ... on this tick
C.COLLAPSE_DAMAGE = 0x78          -- what a collapse does to what it arrived under
C.SPREAD_ENABLED = 0x7C
C.SPREAD_DAMAGE = 0x80            -- ... and to the eight tiles beside each one
C.SUPPRESS = 0x84                 -- fill the tunnel in, but quietly
C.SPREAD_INDEX = 0x88
C.HIDE_SELECT = 0x8C              -- a digging tunneler cannot be picked
C.HIDE_TARGET = 0x90              -- ... and nothing aims at it
C.CAMP_X = 0xA0                   -- the enemy's campfire, as find_anchor last saw it
C.CAMP_Y = 0xA4
C.UNDER_BUILDINGS = 0xA8          -- a tunnel may pass beneath the town
C.SPREAD_RADIUS = 0xC4
C.SPREAD_DX = 0xC8
C.SPREAD_DY = 0xCC
C.SPREAD_TILE = 0xD0
C.SPREAD_TX = 0xD4
C.SPREAD_TY = 0xD8
C.FLAT_INDEX = 0xDC
C.AIM_MODE = 0xE4                 -- what the search filter does: 0 off, 1 pin, 2 cone
C.AIM_PIN = 0xE8                  -- ... the one tile a pinned search takes
C.AIM_FROM_X = 0xEC               -- where the search runs from
C.AIM_FROM_Y = 0xF0
C.AIM_DIR_X = 0xF4                -- ... and the way to the enemy's campfire, scaled to 64
C.AIM_DIR_Y = 0xF8
C.AIM_DIR_LENGTH = 0xFC           -- ... squared
C.AIM_UNIT = 0x100                -- the tunneler being aimed, scaled
C.AIM_RANGE = 0x104
C.AIM_OWNER = 0x108
C.AIM_SIEGE = 0x10C
C.GAME_TILE = 0x110               -- what the game's own first search answered
C.GAME_X = 0x114
C.GAME_Y = 0x118
C.OURS = 0x11C                    -- the first aim is a line, not the game's own answer
C.REDIRECT_HOW = 0x120            -- how a tunnel was sent on, or why it was not
C.RECORD = 0x128                  -- the record of the tunneler being aimed
C.SAVE_LADDER_X = 0x12C           -- where the tunnel being extended began
C.SAVE_LADDER_Y = 0x130
C.SAVE_PREVIOUS = 0x134
C.LAST_REDIRECT = 0x138            -- the tick a tunnel was last sent on
C.SEARCHED = 0x13C                -- the first aim ran a search of its own
C.ROUTE_CURRENT = 0x140           -- the route line_front last looked at
C.ROUTE_GEN = 0x144               -- the number of the search a route was laid out by
C.ROUTE_BEST = 0x148              -- how near the campfire the route's end is, squared
C.ROUTE_FOUND = 0x14C             -- fortifications the walk has found so far
C.ROUTE_X = 0x150                 -- where the walk is
C.ROUTE_Y = 0x154
C.WALK_X = 0x158
C.WALK_Y = 0x15C
C.PATH_FOUND = 0x160              -- tiles of path the walk has stepped on so far
C.CAMP_BUILDING = 0x164           -- the enemy's campfire, as a building
C.ANCHOR_ID = 0x168               -- ... the one find_anchor is looking at
C.FAIL_SPOT = 0x16C               -- where the game last refused a path, and until when
C.FAIL_UNTIL = 0x170              -- tunnels arriving there wait
C.REFUSED_CURSOR = 0x174          -- the next slot of the targets set aside
C.EXTEND_FULL = 0x178             -- the extension failed for want of room, not the trace
C.FOLLOW_AT = 0x17C               -- where on its route the tunneller stands
C.FOLLOW_FIRST = 0x180            -- the first fortification standing ahead of it
C.FOLLOW_PICK = 0x184             -- ... and the one it is sent at
C.REFUSED = 0x188                 -- {tile, until}, the targets set aside
C.QUIET = 0x1C8                   -- the path being laid is ours: no rebuild if it fails
C.SW_AVERAGE = 0x1D0              -- stopwatch: a tick's usual length
C.SW_TUNNEL = 0x1D4               -- ... spent in UpdateTunneler this tick
C.SW_QUEUE = 0x1D8                -- ... spent collapsing tunnels from the queue
C.SW_MAX = 0x1DC                  -- ... the dearest single tunneller update
C.SW_MAX_STATE = 0x1E0            -- ... the state it started in
C.SW_MAX_UNIT = 0x1E4
C.SW_MAX_HOW = 0x1E8              -- ... and REDIRECT_HOW after it
C.SW_COUNT = 0x1EC                -- ... tunneller updates this tick
C.SW_TILES = 0x1F0                -- ... tunnel tiles the collapse started on this tick
C.SW_DAMAGE_MAX = 0x1F4           -- ... the dearest single call of the game's damage
C.SW_DAMAGE_CALLS = 0x1F8         -- ... how many calls of it
C.SW_DAMAGE_KIND = 0x1FC          -- ... what the dearest hit: a building type, -1 a wall
C.STEP_ACTIVE = 0x200             -- a tunnel tile is part way through falling in
C.DAMAGE_LEFT = 0x204             -- deterministic damage-call allowance for this tick
C.SEARCH_TICK = 0x208             -- the tick the module last ran a search of its own
C.SAVED_ENTRANCE = 0x20C          -- the entrance whose search counter was put aside (scaled)
C.SAVED_COUNTER = 0x210           -- ... and what that counter was before the game's search
C.STEP_RADIUS = 0x214             -- the active tile's radius, fixed when it leaves the queue
C.FILL_UNIT = 0x22C               -- the tunnel being written into the queue
C.FILL_FLAGS = 0x230
C.FILL_TILE = 0x234
C.FILL_X = 0x238
C.FILL_Y = 0x23C
C.FILL_STEP = 0x240
C.FILL_LEFT = 0x244
C.STEP_TILE = 0x248               -- the tile being taken apart this tick
C.STEP_X = 0x24C
C.STEP_Y = 0x250
C.STEP_FLAGS = 0x254
C.STEP_DX = 0x258
C.STEP_DY = 0x25C
C.STEP_THIS_TILE = 0x260
C.STEP_THIS_X = 0x264
C.STEP_THIS_Y = 0x268
C.TICK_LEFT = 0x26C
C.QUEUE_COUNT = 0x270
C.SPEED = 0x274
C.ANCHOR_UNIT = 0x278             -- the tunnel looking for a camp to aim at
C.ANCHOR_FROM = 0x27C             -- the players still to be considered
C.ANCHOR_TO = 0x280
C.ANCHOR_BEST = 0x284             -- how far off the nearest camp so far is
C.ANCHOR_X = 0x288
C.ANCHOR_Y = 0x28C
C.STEP_DAMAGE = 0x2A8             -- what this one tile is taking
C.FAMILY_DAMAGE = 0x2C4           -- the damage running now is this module's, so stairs
                                  -- and crenellations take it too
C.FAMILY_READY = 0x2C8            -- ... and the widening that lets them is in
C.QUEUE = 0x2E8
C.ZONES = C.QUEUE + QUEUE_MAX * 16
C.RECORDS = C.ZONES + ZONE_COUNT * ZONE_SIZE
C.LINES = C.RECORDS + RECORD_COUNT * RECORD_SIZE     -- four lines per player
C.PLAN_BUFFER = C.LINES + (PLAYER_COUNT + 1) * LINE_BLOCK  -- a plan being extended
C.ROUTE_TEMP = C.PLAN_BUFFER + PLAN_BYTES                -- a route being read out
C.PATH_TEMP = C.ROUTE_TEMP + ROUTE.found * 12            -- ... and its path
C.ROUTES = C.PATH_TEMP + ROUTE.pathMax * 4               -- one route to every line
C.ORIGINS = C.ROUTES + (PLAYER_COUNT + 1) * 4 * ROUTE.size  -- where each line began: x + 1, y
C.JOIN_DISTANCE = C.ORIGINS + (PLAYER_COUNT + 1) * 4 * 8    -- how near a line a tunnel must start
C.STRIKE_COUNT = C.JOIN_DISTANCE + 4    -- tunnels whose entrance fell while they dug ...
C.STRIKES = C.STRIKE_COUNT + 4          -- ... {tile, x, y, owner}, struck next tick
C.OVERLAY_ON = C.STRIKES + ROUTE.strikeMax * 16  -- the tunnel mark is drawn (overlay.lua)
C.OVERLAY_REBUILD = C.OVERLAY_ON + 4    -- ... and has to be rebuilt: set in the baseline, so every load does
C.SW_REPORT_TICK = C.OVERLAY_REBUILD + 4  -- stopwatch: the first tick a slow tick may get a line
C.SW_UNREPORTED = C.SW_REPORT_TICK + 4    -- ... the slow ticks since the last line without one
C.SW_LAST = C.SW_UNREPORTED + 4           -- ... and when this tick started (cycles, 8 bytes)
C.SIZE = C.SW_LAST + 8

---------------------------------------------------------------------------------------
-- Defaults
---------------------------------------------------------------------------------------
-- The GUI hands enable() only what it has saved, never the defaults in options.yml, so a
-- module nobody has opened in the GUI gets an empty table. These are the real defaults.
local DEFAULTS = {
  denial = { enabled = false, sliderValue = 100, message = false },
  terrain = { enabled = false },
  retarget = { enabled = false, range = DEFAULT_SEARCH_RANGE, max = 10, join_distance = 15,
    stop_when_dead = true },
  targets = { towers_and_gates = false, under_buildings = false },
  collapse = { enabled = false, damage = 2500, spread = false, spread_damage = 60, spread_radius = 2,
    tiles_per_second = 80, entrance_lost = false, spare_friendly = false },
  digging = { unselectable = false, untargetable = false, trap_proof = false, overlay = false, range = 80,
    need_target = false },
  diagnostics = { enabled = false },
  ui = { enabled = false },
  stances = { enabled = false },
  raids = { enabled = false },
}

-- What each hook writes into the report block, and what the decision code at +0x1C means.
-- Nothing here runs unless diagnostics are switched on, and then only when a tunnel
-- arrives, a tunnel collapses, or somebody tries to build within twenty tiles of a zone.
local REPORT_WORDS = {
  [11] = "tunnel arrived on a fortification, collapsing; every denial slot is in use",
  [12] = "tunnel arrived on a fortification, collapsing; denial laid",
  [13] = "tunnel arrived on a fortification, collapsing; its time added to the denial there",
  [20] = "building attempt near a denial, not refused",
  [21] = "building attempt inside a denial, refused",
  [40] = "tunnel dug in (tile = its target, b = the game's own, c = its line, "
      .. "d = 1 joined the line, 2 started a line, 3 the line was the game's own answer)",
  [41] = "tunnel arrived on a fortification, collapsing",
  [42] = "tunnel arrived on empty ground and is sent on (tile = its new target, "
      .. "b = 7 along its line's route, 1 to its line by a search, 2 towards the campfire, "
      .. "3 widening the way in, c = its line, d = times sent on)",
  [43] = "tunnel arrived on empty ground and collapses there (b = 4 sent on as often as "
      .. "allowed, 5 nothing in reach, 8 the tunnel is as long as a plan can hold, 10 its target's lord is dead, e = where "
      .. "the tunnel ends, g = its length)",
  [46] = "the game would not lay the path; the target is set aside and tunnels here wait a "
      .. "moment (tile = the target, flags = its flags, c = the line, d = tries, "
      .. "e = where the tunnel stands, f = that tile's flags, g = its plan so far)",
  [47] = "a slow tick (a = its length, tile = spent in tunneller updates, flags = spent "
      .. "collapsing tunnels, b = the dearest single tunneller update, c = the dearest "
      .. "single call of the game's damage, d = calls of it, e = what that one hit (a "
      .. "building type, -1 a wall), f = tunnel tiles the collapse started on, g = slow "
      .. "ticks since the last line that got none; all times in units of 1024 CPU cycles; "
      .. "at most one line a second)",
  [48] = "an AI tunneller joins a raid troop, as a maceman would (a = the unit, "
      .. "tile = its player)",
  [49] = "an AI wanted a raid tunneller but has no Tunneler's Guild; it recruits its next "
      .. "raid unit instead (a = the player)",
  [44] = "a line laid out its route to the campfire (a = player, tile = the first "
      .. "fortification on it, flags = tiles on its path, b = fortifications on it, "
      .. "c = how far the search reached)",
  [45] = "a line's path would not lay; the tunnel keeps the game's own target (b = laid)",
  [54] = "a digging tunnel's entrance was destroyed from outside and the tunnel falls in "
      .. "(a = the tunneller, b = its state, c = the game code that did it, d = the unit "
      .. "being updated then, e = that unit's type, f = its owner, g = the tunnel's owner)",
  [55] = "the game ends a digging tunnel on the spot: entrance gone, tunneller gone, no "
      .. "collapse (a = the tunneller, flags = entrance state, c = plan index, d = plan "
      .. "length, e = entrance, g = owner's AI attack state)",
  [56] = "the game would not lay the path to its own target (a = the tunneller, tile = the "
      .. "target, flags = its tile flags, b = the tunneller's tile flags, c = their areas "
      .. "(tunneller * 65536 + target), d = path traces that failed, e = search distance at "
      .. "target * 65536 + at tunneller, f = search number at target * 65536 + at tunneller, "
      .. "g = current search number * 65536 + 32768 if the climb flag was left set + building "
      .. "on the target)",
  [59] = "nothing to dig at within the tunnel range; the tunneller stays above ground "
      .. "(a = the tunneller, tile = where it stands)",
  [57] = "a digging tunneller's entrance is gone or no longer its own (a = the tunneller, "
      .. "b = its state, c = the entrance, d = its state, e = its type, f = its tunneller, "
      .. "g = owner's AI attack state; 8 and 9 = the attack is being called off)",
  [58] = "a tunneller stopped digging without arriving (a = the tunneller, flags = entrance "
      .. "state, b = state before, c = state now, d = dying, e = alive (2), f = move status, "
      .. "g = owner's AI attack state)",
}

---------------------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------------------

local readByte = core.readByte
local readInteger = core.readInteger
local writeInteger = core.writeInteger

---Scan for a pattern this module can live without. Modules load in the order the config
---lists them and rewrite game code as they go, so a pattern that has been overwritten has
---to switch its feature off, not take the game down at launch.
---@param pattern string
---@param purpose string
---@return number|nil
local function scanOptional(pattern, purpose)
  local found, address = pcall(core.AOBScan, pattern)
  if found then return address end
  log(INFO, "improved-tunnelers: " .. purpose .. " was not found.")
end

---True when the bytes at base + offset are the ones this module expects.
---@param base number
---@param offsets table<number, table> offset -> expected bytes
---@param purpose string
---@return boolean
local function guardsHold(base, offsets, purpose)
  for offset, expected in pairs(offsets) do
    for index, byte in ipairs(expected) do
      local found = readByte(base + offset + index - 1) & 0xFF
      if found ~= byte then
        log(WARNING, string.format(
          "improved-tunnelers: %s does not look the way it should at +0x%X (found 0x%02X, "
          .. "expected 0x%02X); that part of the module is off.",
          purpose, offset + index - 1, found, byte))
        return false
      end
    end
  end
  return true
end

---Where a six-byte conditional jump goes.
---@param address number
---@return number
local function jumpTarget(address)
  return (address + 6 + readInteger(address + 2)) & 0xFFFFFFFF
end

---Read a pointer-sized value as the unsigned address it is.
---@param address number
---@return number
local function readAddress(address)
  return readInteger(address) & 0xFFFFFFFF
end

---The handler another extension redirected this entry to, or nil. A jump, or a call as
---core.hookCode writes it, whose landing finds its hook by the return address; the second
---result is then that return address. That handler runs the replaced instructions itself;
---code in the game image is not one.
---@param address number
---@return number|nil, number|nil
local function redirectedTo(address)
  local opcode = readByte(address) & 0xFF
  if opcode ~= 0xE9 and opcode ~= 0xE8 then return nil end
  local target = (address + 5 + readInteger(address + 1)) & 0xFFFFFFFF
  local imageFirst, imageLast = ucp.internal.getMainImageRange()
  if target >= imageFirst and target <= imageLast then return nil end
  return target, opcode == 0xE8 and address + 5 or nil
end

---The target of the five byte call at this address.
---@param address number
---@return number
local function callTarget(address)
  local relative = readInteger(address + 1)
  return (address + 5 + relative) & 0xFFFFFFFF
end

local function jumpBytes(address, destination, size)
  local bytes = { 0xE9, table.unpack(core.itob(core.getRelativeAddress(address, destination, -5))) }
  for _ = 6, size do
    bytes[#bytes + 1] = 0x90
  end
  return bytes
end

local function setting(config, group, name, low, high, fallback)
  local default = fallback
  if default == nil then default = DEFAULTS[group][name] end
  local section = config[group]
  local value = section and section[name]
  if value == nil then return default end
  local label = "Improved Tunnelers: " .. group .. "." .. name
  if type(value) ~= type(default) then
    log(ERROR, label .. " must be a " .. type(default) .. ". Using the default.")
  elseif not low or (value >= low and value <= high and value % 1 == 0) then
    return value
  else
    log(WARNING, label .. " is outside the allowed values. Using the default.")
  end
  return default
end

return {

  enable = function(self, config)
    if config ~= nil and type(config) ~= "table" then
      log(ERROR, "Improved Tunnelers settings must be a table.")
    end
    local settings = {}
    if type(config) == "table" then
      for group in pairs(DEFAULTS) do
        if type(config[group]) == "table" then
          settings[group] = config[group]
        elseif config[group] ~= nil then
          log(ERROR, "Improved Tunnelers: " .. group .. " settings must be a table.")
        end
      end
    end
    config = settings

    local denialOn = setting(config, "denial", "enabled")
    local denialTicks = setting(config, "denial", "sliderValue", 1, 2400)
    if config.denial and config.denial.sliderValue == nil and config.denial.seconds ~= nil then
      denialTicks = math.max(1, setting(config, "denial", "seconds", 0, 60,
        DEFAULTS.denial.sliderValue / TICKS_PER_SECOND) * TICKS_PER_SECOND)
    end
    local terrainOn = setting(config, "terrain", "enabled")
    local messageOn = setting(config, "denial", "message")
    local retargetOn = setting(config, "retarget", "enabled")
    -- How far a tunnel may be dug: the game's own widening search, capped at digging.range.
    -- Without those five reaches the game's 80 tiles hold everywhere.
    local digRange = setting(config, "digging", "range", 10, 80)
    local reachSite = digRange ~= VANILLA_RANGE and scanOptional(ROUTE.findTarget, "the tunnel reach") or nil
    for offset, reach in pairs(reachSite and ROUTE.reaches or {}) do
      if readByte(reachSite + offset) & 0xFF ~= 0xB9 or readInteger(reachSite + offset + 1) ~= reach then
        reachSite = nil
        break
      end
    end
    if digRange ~= VANILLA_RANGE and reachSite == nil then
      log(ERROR, "The tunnel reach could not be set; tunnels dig as far as the game lets them.")
      digRange = VANILLA_RANGE
    end
    ROUTE.digRange = digRange
    local retargetRange = math.min(setting(config, "retarget", "range", 20, 200), digRange)
    local retargetMax = setting(config, "retarget", "max", 1, 30)
    local targetsOn = setting(config, "targets", "towers_and_gates")
    local collapseOn = setting(config, "collapse", "enabled")
    local collapseDamage = setting(config, "collapse", "damage", 1, 10000)
    local spreadOn = setting(config, "collapse", "spread")
    local unselectableOn = setting(config, "digging", "unselectable")
    local untargetableOn = setting(config, "digging", "untargetable")
    local trapProofOn = setting(config, "digging", "trap_proof")
    local entranceLostOn = setting(config, "collapse", "entrance_lost")
    local joinDistance = setting(config, "retarget", "join_distance", 0, 80)
    local underOn = setting(config, "targets", "under_buildings")
    local spreadDamage = setting(config, "collapse", "spread_damage", 0, 1000)
    local spreadRadius = spreadOn and setting(config, "collapse", "spread_radius", 0, 8)
      or DEFAULTS.collapse.spread_radius
    local collapseSpeed = setting(config, "collapse", "tiles_per_second", 1, ROUTE.collapseSpeedMax)
    if config.collapse and config.collapse.tiles_per_second == nil and config.collapse.speed ~= nil then
      collapseSpeed = setting(config, "collapse", "speed", 1, ROUTE.collapseSpeedMax / TICKS_PER_SECOND,
        DEFAULTS.collapse.tiles_per_second / TICKS_PER_SECOND) * TICKS_PER_SECOND
    end
    local diagnosticsOn = setting(config, "diagnostics", "enabled")
    local uiOn = setting(config, "ui", "enabled")
    local stancesOn = setting(config, "stances", "enabled")
    local raidsOn = setting(config, "raids", "enabled")
    local overlayOn = setting(config, "digging", "overlay")
    -- The collapse queue carries every feature below that works on a collapsing tunnel. A
    -- tunnel sent on can run 800 tiles, which the game's one-call collapse freezes on.
    ROUTE.spareOn = setting(config, "collapse", "spare_friendly")
    local collapseWanted = collapseOn or terrainOn or spreadOn or entranceLostOn or overlayOn
      or ROUTE.spareOn
    local queueWanted = collapseWanted or retargetOn
    -- Where a tunnel goes, and what happens where it arrives.
    local routingOn = denialOn or retargetOn or diagnosticsOn
    local state = require('state')
    local ok, support = pcall(state.prepare)
    if not ok then
      log(ERROR, "Improved Tunnelers is off. Save support is unavailable. " .. tostring(support))
      return
    end
    self.stateSupport = support
    local layout = {
      queue = QUEUE_MAX, zones = ZONE_COUNT, records = RECORD_COUNT,
      lines = (PLAYER_COUNT + 1) * 4, refused = ROUTE.refused,
      routeSize = ROUTE.size, entries = ROUTE.entries,
      pathMax = ROUTE.pathMax, pathOffset = ROUTE.pathOffset,
    }
    if not (queueWanted or routingOn or targetsOn or underOn or unselectableOn or untargetableOn
        or trapProofOn or uiOn or stancesOn or raidsOn or digRange ~= VANILLA_RANGE
        or setting(config, "digging", "need_target")) then
      local attached, reason = pcall(state.attach, self, C, layout)
      if not attached then log(ERROR, "Improved Tunnelers save support is off. " .. tostring(reason)) end
      log(INFO, "improved-tunnelers: every option is off; the game is left unchanged.")
      return
    end

    ---------------------------------------------------------------------------------
    -- Find the game code
    ---------------------------------------------------------------------------------

    local updateWanted = setting(config, "digging", "need_target") or queueWanted or routingOn or targetsOn or underOn or unselectableOn
      or untargetableOn or trapProofOn or stancesOn
    local tunneler = updateWanted and scanOptional(AOB_UPDATE_TUNNELER, "the tunneler's update function")
      or nil
    if tunneler ~= nil and not guardsHold(tunneler, TUNNELER_GUARDS,
        "the tunneler's update function") then
      tunneler = nil
    end

    local currentUnit, unitBase, buildingBase, tileFlags, buildingTiles, unitsState

    -- Where each player's keep is, for aiming tunnels towards it.
    local keepIds, campIds
    local keepSite = retargetOn and scanOptional(AOB_KEEP_OF_PLAYER, "the player's keep") or nil
    if keepSite ~= nil and guardsHold(keepSite, KEEP_GUARDS, "the player's keep") then
      keepIds = readAddress(keepSite + KEEP_IDS_OPERAND)
    end
    local campSite = retargetOn and scanOptional(AOB_CAMPGROUND_OF_PLAYER, "the player's campground") or nil
    if campSite ~= nil and guardsHold(campSite, CAMP_GUARDS, "the player's campground") then
      campIds = readAddress(campSite + CAMP_IDS_OPERAND)
    end
    if tunneler ~= nil then
      currentUnit = readAddress(tunneler + TUNNELER_CURRENT_UNIT_OPERAND)
      unitBase = (readAddress(tunneler + TUNNELER_OWNER_OPERAND) - UNIT_OWNER) & 0xFFFFFFFF
      buildingBase = (readAddress(tunneler + TUNNELER_BUILDING_OPERAND) - 0xF0) & 0xFFFFFFFF
      tileFlags = readAddress(tunneler + TUNNELER_TILE_FLAGS_OPERAND)
      buildingTiles = readAddress(tunneler + TUNNELER_BUILDING_TILE_OPERAND)
      unitsState = readAddress(tunneler + TUNNELER_UNITS_STATE_OPERAND)
    end

    local tickSite = (queueWanted or routingOn or setting(config, "digging", "need_target"))
      and scanOptional(AOB_TICK_COUNTER, "the game tick counter")
    local ticks = tickSite and readAddress(tickSite + 8) or nil
    if diagnosticsOn and not (tunneler and ticks) then
      diagnosticsOn = false
      log(ERROR, "Tunneler diagnostics are off. The update and tick bindings could not be verified.")
    end

    ---------------------------------------------------------------------------------
    -- The module's own memory
    ---------------------------------------------------------------------------------

    local control = core.allocate(C.SIZE, true)
    local zones = control + C.ZONES
    local records = control + C.RECORDS

    writeInteger(control + C.DENIAL_ENABLED, denialOn and 1 or 0)
    writeInteger(control + C.DENIAL_DURATION, denialTicks)
    writeInteger(control + C.RETARGET_ENABLED, retargetOn and 1 or 0)
    writeInteger(control + C.RETARGET_RANGE, retargetRange)
    writeInteger(control + C.RETARGET_MAX, retargetMax)
    writeInteger(control + C.SEARCH_TICK, -1)
    writeInteger(control + C.UI_ENABLED, uiOn and 1 or 0)
    writeInteger(control + C.STANCE_ENABLED, stancesOn and 1 or 0)
    writeInteger(control + C.RAIDS_ENABLED, raidsOn and 1 or 0)
    writeInteger(control + C.TARGETS_ENABLED, targetsOn and 1 or 0)
    writeInteger(control + C.COLLAPSE_DAMAGE, collapseDamage)
    writeInteger(control + C.SPREAD_ENABLED, spreadOn and 1 or 0)
    writeInteger(control + C.SPREAD_DAMAGE, spreadDamage)
    writeInteger(control + C.SPREAD_RADIUS, spreadRadius)
    writeInteger(control + C.SPEED, collapseSpeed)
    writeInteger(control + C.HIDE_SELECT, unselectableOn and 1 or 0)
    writeInteger(control + C.HIDE_TARGET, untargetableOn and 1 or 0)
    writeInteger(control + C.UNDER_BUILDINGS, underOn and 1 or 0)
    writeInteger(control + C.DIAGNOSTICS, diagnosticsOn and 1 or 0)
    writeInteger(control + C.JOIN_DISTANCE, joinDistance)
    writeInteger(control + C.RING_CURSOR, records)
    writeInteger(control + C.REFUSED_CURSOR, control + C.REFUSED)

    self.control = control
    self.patched = {}
    self.markReady = false

    -- Where the hooks report to. They fill the report block and call this pad; the pad is
    -- five NOPs and a ret with a lua detour on it, so nothing runs in the game's own code
    -- path except the call itself, and only when diagnostics are on. Tunnels arriving and
    -- collapsing are rare events, but the build check is not: every tile of every wall the
    -- AI lays down goes through it, and an unthrottled version of this wrote seventy
    -- thousand lines in seven minutes of play. So the build check reports at most one line
    -- a second; the tunnel hooks, which speak only when a tunnel arrives, are left alone.
    local report = control + C.REPORT
    local reportPad = 0
    if diagnosticsOn then
      local ok, reason = pcall(function()
        reportPad = core.allocateCode({ 0x90, 0x90, 0x90, 0x90, 0x90, 0xC3 })
        core.detourCode(function(registers)
          local code = readInteger(report + 0x1C)
          log(INFO, string.format(
            "improved-tunnelers: %s | a=%d tile=%d flags=0x%X b=%d c=%d d=%d e=%d f=%d g=%d",
            REPORT_WORDS[code] or ("report " .. tostring(code)),
            readInteger(report), readInteger(report + 4), readInteger(report + 8) & 0xFFFFFFFF,
            readInteger(report + 12), readInteger(report + 16), readInteger(report + 20),
            readInteger(report + 24), readInteger(report + 32), readInteger(report + 36)))
          return registers
        end, reportPad, 5)
      end)
      if not ok then
        diagnosticsOn = false
        writeInteger(control + C.DIAGNOSTICS, 0)
        log(ERROR, "Tunneler diagnostics are off. " .. tostring(reason))
      end
    end

    local pending
    local function stage(address, bytes)
      pending[#pending + 1] = { address = address, bytes = core.readBytes(address, #bytes), code = bytes }
    end
    local function writeJump(address, destination, size)
      stage(address, jumpBytes(address, destination, size))
    end
    local function buildPatches(build)
      pending = {}
      local ok, result = pcall(build)
      local patches = pending
      pending = nil
      if not ok then return nil, result end
      return patches, result
    end
    local function prepare(feature, build)
      local patches, result = buildPatches(build)
      if not patches then
        log(ERROR, feature .. " is off. " .. tostring(result))
        return nil
      end
      return patches, result
    end
    local function publish(feature, patches)
      if not patches then return false end
      local written = 0
      local ok, reason = pcall(function()
        for index, patch in ipairs(patches) do
          written = index
          core.writeCodeBytes(patch.address, patch.code)
        end
      end)
      if not ok then
        for index = written, 1, -1 do
          local patch = patches[index]
          pcall(core.writeCodeBytes, patch.address, patch.bytes)
        end
        log(ERROR, feature .. " is off. " .. tostring(reason))
        return false
      end
      for _, patch in ipairs(patches) do
        patch.code = nil
        self.patched[#self.patched + 1] = patch
      end
      return true
    end
    local function install(feature, build)
      return publish(feature, prepare(feature, build))
    end

    ---------------------------------------------------------------------------------
    -- 1 and 2. What happens when a tunnel arrives under its target
    ---------------------------------------------------------------------------------
    -- Both features hang off the same moment - the tile is still exactly as the tunnel
    -- found it there - so they share one hook: something standing on it means the collapse
    -- will take it and a denial is laid, nothing standing on it means the target has gone
    -- and the tunneler is sent back to the game's own search.

    local denialReady, retargetReady = false, false
    local collapseReady, targetReady, familyReady = false, false, false
    local teamSite = (retargetOn or denialOn or ROUTE.spareOn) and scanOptional(AOB_PLAYER_TEAMS, "the player team table") or nil
    local enemySite = denialOn and scanOptional(AOB_ENEMY_TOO_CLOSE, "the build denial check") or nil

    -- The game's own target search, and the three addresses it works through, all read
    -- out of the function that drives it.
    local finder, search = nil, nil
    if tunneler ~= nil and (retargetOn or targetsOn or underOn or diagnosticsOn
        or ROUTE.spareOn or setting(config, "digging", "need_target")) then
      finder = callTarget(tunneler + TUNNELER_FIND_TARGET_CALL)
      if guardsHold(finder, FIND_GUARDS, "the tunnel target search") then
        search = callTarget(finder + FIND_SEARCH_CALL)
        if not guardsHold(search, SEARCH_GUARDS, "the tunnel target search") then
          search = nil
        end
      end
    end

    -- Whose is it: every place a tunnel does damage asks this first.
    if ROUTE.spareOn and not (teamSite and search) then
      ROUTE.spareOn = false
      log(ERROR, "Tunnels sparing friendly buildings is off. The team table or the tunnel target "
        .. "search was not found.")
    end
    ROUTE.friend = ROUTE.spareOn and core.allocateAssembly(templates.friendly_tile, {
      BUILDING_TILE_ADDRESS = buildingTiles,
      BUILDING_STRIDE = SEARCH_STRIDE,
      BUILDING_OWNER_ADDRESS = (buildingBase + ROUTE.buildingOwner) & 0xFFFFFFFF,
      TILE_FLAGS_ADDRESS = tileFlags,
      WALL_FAMILY = WALL_FAMILY_FLAGS,
      WALL_OWNER_ADDRESS = readAddress(search + ROUTE.wallOwnerOperand),
      TEAMS_ADDRESS = readAddress(teamSite + OFFSET_PLAYER_TEAMS),
    }) or core.allocateAssembly(templates.friendly_never, {})

    if (keepIds == nil) ~= (campIds == nil) then
      log(INFO, "improved-tunnelers: only one of the keep and the campground was found; "
        .. "tunnels aim at whichever is there.")
    end

    -- Where each row of the map starts, for working out a tile from an x and a y.
    local rowTable
    if tunneler ~= nil and queueWanted then
      local setDestination = callTarget(tunneler + TUNNELER_SET_DESTINATION_CALL)
      if guardsHold(setDestination, { [ROW_TABLE_GUARD_OFFSET] = { 0x03, 0x3C, 0x85 } },
          "the map's rows") then
        rowTable = readAddress(setDestination + ROW_TABLE_OPERAND)
      end
    end

    -- Which camp the tunnels should be working towards. Without the native team
    -- table, leave camp targeting unavailable instead of inventing alliance data.
    local anchor
    local teamTable
    if teamSite ~= nil then
      teamTable = readAddress(teamSite + OFFSET_PLAYER_TEAMS)
    end
    local walk, walkReady
    if tunneler ~= nil and ticks ~= nil and queueWanted then
      walk = callTarget(tunneler + TUNNELER_TUNNEL_DAMAGE_CALL)
      walkReady = guardsHold(walk, DAMAGE_WALK_GUARDS, "the tunnel collapse")
    end
    local function prepareCollapse()
      if not walkReady then error("The tunnel collapse code could not be verified.", 0) end
      local tickSite = scanOptional(AOB_UPDATE_UNITS, "the game's pass over its units")
      local brush = walkReady and callTarget(walk + TERRAIN.brushCall) or nil
      local brushReady = brush ~= nil and guardsHold(brush, TERRAIN.guards, "the tunnel terrain brush")
      if brushReady then
        local nativeMap = readAddress(walk + DAMAGE_WALK_TILE_MAP_OPERAND)
        brushReady = readAddress(walk + 0x71) == nativeMap
          and readAddress(walk + TERRAIN.walkHook + 3) == tileFlags
          and readAddress(walk + DAMAGE_WALK_LIVE_HEIGHT_OPERAND) == nativeMap + 0x29FA30
          and readAddress(walk + DAMAGE_WALK_BASE_HEIGHT_OPERAND) == nativeMap + 0x2B3440
          and readAddress(walk + TERRAIN.zeroHeight + 2) == nativeMap + 0x29FA30
          and readAddress(brush + 0x80) == readAddress(walk + DAMAGE_WALK_PATH_STATE_OPERAND)
          and readAddress(brush + 0xA2) == readAddress(walk + DAMAGE_WALK_PATH_STATE_OPERAND)
          and callTarget(brush + 0xA6) == callTarget(walk + DAMAGE_WALK_UPDATE_CALL)
      end
      if not (brushReady and tickSite and rowTable
          and guardsHold(tickSite, TICK_GUARDS, "the game's pass over its units")) then
        error("The terrain and collapse queue bindings could not be verified.", 0)
      end
      local tileMapState = readAddress(walk + DAMAGE_WALK_TILE_MAP_OPERAND)
      local processDamage = callTarget(walk + DAMAGE_WALK_DAMAGE_CALL)

      if terrainOn then
        local restore = core.allocateAssembly(templates.restore_tunnel_height, {
          WALL_FAMILY = WALL_FAMILY_FLAGS,
          RETURN_ADDRESS = brush + TERRAIN.heightHook + 7,
          UPDATE_ADDRESS = brush + TERRAIN.pathUpdate,
          SKIP_ADDRESS = brush + TERRAIN.nextTile,
        })
        writeJump(brush + TERRAIN.heightHook, restore, 7)
        -- The native cleanup walk is also called on tunneler death. Restore
        -- each brush footprint before its center is sorted for damage, since
        -- digging can raise neighbours even when the center has a building.
        local restorePath = core.allocateAssembly(templates.restore_tunnel_path_tile, {
          TILE_FLAGS_ADDRESS = tileFlags,
          TILE_MAP_STATE_ADDRESS = tileMapState,
          TERRAIN_BRUSH_ADDRESS = brush,
          RETURN_ADDRESS = walk + TERRAIN.walkHook + 11,
        })
        writeJump(walk + TERRAIN.walkHook, restorePath, 11)
        writeJump(walk + TERRAIN.cleanupBranch, walk + 0xA0, 22)
      end

      -- Stairs and crenellations are sorted out of the game's own damage before it does
      -- anything; widening that one test hands them to the wall loop instead, which
      -- already knows how to damage them, how to have them drawn damaged and how to
      -- clear them away. It only holds while this module's own damage is running.
      if guardsHold(processDamage, DAMAGE_GUARDS, "the game's own damage") then
        local family = core.allocateAssembly(templates.damage_family, {
          STAIR_FAMILY = STAIR_FAMILY_FLAGS,
          FAMILY_ACTIVE_ADDRESS = control + C.FAMILY_DAMAGE,
          CARRY_ON_ADDRESS = processDamage + DAMAGE_WALL_CARRY_ON,
          NOTHING_ADDRESS = processDamage + DAMAGE_NOTHING,
        })
        writeJump(processDamage + DAMAGE_WALL_TEST, family, DAMAGE_WALL_TEST_SIZE)
        writeInteger(control + C.FAMILY_READY, 1)
        familyReady = true
      end
      -- One byte a building type, 1 where the shaking leaves the building standing.
      local fortified = core.allocate(BUILDING_TYPE_LIMIT + 1, true)
      for _, kind in ipairs(FORTIFIED_TYPES) do
        core.writeByte(fortified + kind, 1)
      end

      local queue = control + C.QUEUE
      -- The tunnel mark (overlay.lua): its memory first, since the queue clears marks.
      local mark = require("overlay").prepare(overlayOn,
        control, C)
      mark.OVERLAY_REBUILD_ADDRESS = require("overlay").rebuildRoutine({
        REBUILD_ADDRESS = mark.REBUILD_ADDRESS, QUEUE_ADDRESS = queue,
        QUEUE_COUNT_ADDRESS = control + C.QUEUE_COUNT, QUEUE_MAX = QUEUE_MAX,
        GROUND_DONE = ROUTE.groundDone })
      -- The ground under one queued tile, put back as the collapse reaches it.
      local ground = core.allocateAssembly(templates.queue_ground, {
        TERRAIN_FIX = terrainOn and 1 or 0,
        STEP_TILE_ADDRESS = control + C.STEP_TILE,
        STEP_X_ADDRESS = control + C.STEP_X,
        STEP_Y_ADDRESS = control + C.STEP_Y,
        TILE_FLAGS_ADDRESS = tileFlags,
        BUILDING_TILE_ADDRESS = buildingTiles,
        LIVE_HEIGHT_ADDRESS = readAddress(walk + DAMAGE_WALK_LIVE_HEIGHT_OPERAND),
        BASE_HEIGHT_ADDRESS = readAddress(walk + DAMAGE_WALK_BASE_HEIGHT_OPERAND),
        TILE_MAP_STATE_ADDRESS = tileMapState,
        TERRAIN_BRUSH_ADDRESS = brush,
        OVERLAY = mark.OVERLAY,
        OVERLAY_TILES = mark.OVERLAY_TILES,
        MARKS_ADDRESS = mark.MARKS_ADDRESS,
      })

      -- Writing a tunnel into the queue; only what does not fit has its ground put back now.
      local fill = core.allocateAssembly(templates.queue_fill, {
        FILL_UNIT_ADDRESS = control + C.FILL_UNIT,
        FILL_FLAGS_ADDRESS = control + C.FILL_FLAGS,
        FILL_TILE_ADDRESS = control + C.FILL_TILE,
        FILL_X_ADDRESS = control + C.FILL_X,
        FILL_Y_ADDRESS = control + C.FILL_Y,
        FILL_STEP_ADDRESS = control + C.FILL_STEP,
        FILL_LEFT_ADDRESS = control + C.FILL_LEFT,
        QUEUE_ADDRESS = queue,
        QUEUE_COUNT_ADDRESS = control + C.QUEUE_COUNT,
        QUEUE_MAX = QUEUE_MAX,
        TERRAIN_FIX = terrainOn and 1 or 0,
        TILE_FLAGS_ADDRESS = tileFlags,
        BUILDING_TILE_ADDRESS = buildingTiles,
        LIVE_HEIGHT_ADDRESS = readAddress(walk + DAMAGE_WALK_LIVE_HEIGHT_OPERAND),
        BASE_HEIGHT_ADDRESS = readAddress(walk + DAMAGE_WALK_BASE_HEIGHT_OPERAND),
        TILE_MAP_STATE_ADDRESS = tileMapState,
        TERRAIN_BRUSH_ADDRESS = brush,
        DIRECTIONS_ADDRESS = readAddress(walk + DAMAGE_WALK_DIRECTIONS_OPERAND),
        X_DELTAS_ADDRESS = readAddress(walk + DAMAGE_WALK_X_DELTAS_OPERAND),
        Y_DELTAS_ADDRESS = readAddress(walk + DAMAGE_WALK_Y_DELTAS_OPERAND),
        UNIT_PATH_LENGTH = (unitBase + UNIT_PATH_LENGTH) & 0xFFFFFFFF,
        UNIT_PATH_PLAN = (unitBase + UNIT_PATH_PLAN) & 0xFFFFFFFF,
        UNIT_LADDER_X = (unitBase + UNIT_LADDER_X) & 0xFFFFFFFF,
        UNIT_LADDER_Y = (unitBase + UNIT_LADDER_Y) & 0xFFFFFFFF,
        UNIT_PREVIOUS_TILE = (unitBase + UNIT_PREVIOUS_TILE) & 0xFFFFFFFF,
        OVERLAY = mark.OVERLAY,
        OVERLAY_TILES = mark.OVERLAY_TILES,
        MARKS_ADDRESS = mark.MARKS_ADDRESS,
      })

      -- One tile of it: what stands about is shaken.
      local step = core.allocateAssembly(templates.queue_step, {
        FRIEND_ADDRESS = ROUTE.friend,
        WALL_FAMILY = WALL_FAMILY_FLAGS,
        STOCKPILE = ROUTE.stockpileFlag,
        FORTIFIED_ADDRESS = fortified,
        TYPE_LIMIT = BUILDING_TYPE_LIMIT,
        TUNNEL_DAMAGE = TUNNEL_DAMAGE,
        TUNNEL_TYPE = ROUTE.tunnelType,
        STEP_DAMAGE_ADDRESS = control + C.STEP_DAMAGE,
        BUILDING_STRIDE = SEARCH_STRIDE,
        BUILDING_TYPE_ADDRESS = (buildingBase + BUILDING_TYPE) & 0xFFFFFFFF,
        STEP_RADIUS_ADDRESS = control + C.STEP_RADIUS,
        STEP_X_ADDRESS = control + C.STEP_X,
        STEP_Y_ADDRESS = control + C.STEP_Y,
        STEP_FLAGS_ADDRESS = control + C.STEP_FLAGS,
        STEP_DX_ADDRESS = control + C.STEP_DX,
        STEP_DY_ADDRESS = control + C.STEP_DY,
        STEP_THIS_TILE_ADDRESS = control + C.STEP_THIS_TILE,
        STEP_THIS_X_ADDRESS = control + C.STEP_THIS_X,
        STEP_THIS_Y_ADDRESS = control + C.STEP_THIS_Y,
        SPREAD_DAMAGE_ADDRESS = control + C.SPREAD_DAMAGE,
        ROW_TABLE_ADDRESS = rowTable,
        MAP_LIMIT = MAP_LIMIT,
        TILE_FLAGS_ADDRESS = tileFlags,
        BUILDING_TILE_ADDRESS = buildingTiles,
        TILE_MAP_STATE_ADDRESS = tileMapState,
        PROCESS_DAMAGE_ADDRESS = processDamage,
        FAMILY_ACTIVE_ADDRESS = control + C.FAMILY_DAMAGE,
        STEP_ACTIVE_ADDRESS = control + C.STEP_ACTIVE,
      })

      -- A tunnel whose entrance falls while it digs strikes where it stood, next tick.
      local strike = core.allocateAssembly(templates.strike, {
        FRIEND_ADDRESS = ROUTE.friend,
        STOCKPILE = ROUTE.stockpileFlag,
        WALL_FAMILY = WALL_FAMILY_FLAGS,
        TUNNEL_TYPE = ROUTE.tunnelType,
        BUILDING_STRIDE = SEARCH_STRIDE,
        BUILDING_TYPE_ADDRESS = (buildingBase + BUILDING_TYPE) & 0xFFFFFFFF,
        TILE_FLAGS_ADDRESS = tileFlags,
        BUILDING_TILE_ADDRESS = buildingTiles,
        RESET_TILE_ADDRESS = callTarget(tunneler + TUNNELER_RESET_TILE_CALL),
        TILE_MAP_STATE_ADDRESS = tileMapState,
        PROCESS_DAMAGE_ADDRESS = processDamage,
        DAMAGE_ADDRESS = control + C.COLLAPSE_DAMAGE,
        FAMILY_ACTIVE_ADDRESS = control + C.FAMILY_DAMAGE,
        FAMILY_READY_ADDRESS = control + C.FAMILY_READY,
      })

      -- ... the stopwatch the queue tick calls with diagnostics on ...
      local slowTick = core.allocateAssembly(templates.slow_tick, {
        REPORT_ADDRESS = report,
        REPORT_PAD_ADDRESS = reportPad,
        SW_FLOOR = ROUTE.stopwatchFloor,
        SW_LAST_ADDRESS = control + C.SW_LAST,
        SW_CAP = ROUTE.stopwatchCap,
        SW_REPORT_TICK_ADDRESS = control + C.SW_REPORT_TICK,
        SW_UNREPORTED_ADDRESS = control + C.SW_UNREPORTED,
        REPORT_GAP = TICKS_PER_SECOND,
        SW_AVERAGE_ADDRESS = control + C.SW_AVERAGE,
        SW_TUNNEL_ADDRESS = control + C.SW_TUNNEL,
        SW_QUEUE_ADDRESS = control + C.SW_QUEUE,
        SW_MAX_ADDRESS = control + C.SW_MAX,
        SW_COUNT_ADDRESS = control + C.SW_COUNT,
        SW_TILES_ADDRESS = control + C.SW_TILES,
        SW_DAMAGE_MAX_ADDRESS = control + C.SW_DAMAGE_MAX,
        SW_DAMAGE_CALLS_ADDRESS = control + C.SW_DAMAGE_CALLS,
        SW_DAMAGE_KIND_ADDRESS = control + C.SW_DAMAGE_KIND,
        TICKS_ADDRESS = ticks,
      })

      -- ... and the tick that works through what is queued.
      local tick = core.allocateAssembly(templates.queue_tick, {
        STRIKE_COUNT_ADDRESS = control + C.STRIKE_COUNT,
        STRIKES_ADDRESS = control + C.STRIKES,
        STRIKE_ADDRESS = strike,
        DIAGNOSTICS_ADDRESS = control + C.DIAGNOSTICS,
        SW_LAST_ADDRESS = control + C.SW_LAST,
        SW_CAP = ROUTE.stopwatchCap,
        SW_QUEUE_ADDRESS = control + C.SW_QUEUE,
        SW_TILES_ADDRESS = control + C.SW_TILES,
        SW_DAMAGE_MAX_ADDRESS = control + C.SW_DAMAGE_MAX,
        SW_DAMAGE_CALLS_ADDRESS = control + C.SW_DAMAGE_CALLS,
        SW_DAMAGE_KIND_ADDRESS = control + C.SW_DAMAGE_KIND,
        STEP_ACTIVE_ADDRESS = control + C.STEP_ACTIVE,
        DAMAGE_LEFT_ADDRESS = control + C.DAMAGE_LEFT,
        RADIUS_ADDRESS = control + C.SPREAD_RADIUS,
        STEP_RADIUS_ADDRESS = control + C.STEP_RADIUS,
        STEP_DX_ADDRESS = control + C.STEP_DX,
        STEP_DY_ADDRESS = control + C.STEP_DY,
        STEP_THIS_TILE_ADDRESS = control + C.STEP_THIS_TILE,
        TILE_FLAGS_ADDRESS = tileFlags,
        WALL_FAMILY = WALL_FAMILY_FLAGS,
        BUILDING_TILE_ADDRESS = buildingTiles,
        BUILDING_STRIDE = SEARCH_STRIDE,
        BUILDING_TYPE_ADDRESS = (buildingBase + BUILDING_TYPE) & 0xFFFFFFFF,
        QUEUE_ADDRESS = queue,
        QUEUE_COUNT_ADDRESS = control + C.QUEUE_COUNT,
        SPEED_ADDRESS = control + C.SPEED,
        TICKS_ADDRESS = ticks,
        NORMAL_TICKS = TICKS_PER_SECOND,
        GROUND_ADDRESS = ground,
        GROUND_DONE = ROUTE.groundDone,
        TICK_LEFT_ADDRESS = control + C.TICK_LEFT,
        STEP_TILE_ADDRESS = control + C.STEP_TILE,
        STEP_X_ADDRESS = control + C.STEP_X,
        STEP_Y_ADDRESS = control + C.STEP_Y,
        STEP_FLAGS_ADDRESS = control + C.STEP_FLAGS,
        STEP_ADDRESS = step,
        PATH_STATE_ADDRESS = readAddress(walk + DAMAGE_WALK_PATH_STATE_OPERAND),
        UPDATE_WALK_ADDRESS = callTarget(walk + DAMAGE_WALK_UPDATE_CALL),
        RNG_ADDRESS = readAddress(tickSite + TICK_RNG_OPERAND),
        RETURN_ADDRESS = tickSite + TICK_HOOK + TICK_HOOK_SIZE,
        OVERLAY = mark.OVERLAY,
        REBUILD_ADDRESS = mark.REBUILD_ADDRESS,
        OVERLAY_REBUILD_ADDRESS = mark.OVERLAY_REBUILD_ADDRESS,
        SLOW_TICK_ADDRESS = slowTick,
      })
      writeJump(tickSite + TICK_HOOK, tick, TICK_HOOK_SIZE)

      -- The game's own whole-tunnel collapse, when an entrance is destroyed, goes into the
      -- queue as well.
      do
        if not guardsHold(walk, ROUTE.walkEntryGuard, "the game's tunnel collapse") then
          error("The tunnel collapse entry could not be verified.", 0)
        end
        local walkHook = core.allocateAssembly(templates.tunnel_walk, {
          STRIKE_COUNT_ADDRESS = control + C.STRIKE_COUNT,
          STRIKES_ADDRESS = control + C.STRIKES,
          STRIKE_MAX = entranceLostOn and ROUTE.strikeMax or 0,
          OWN_CALL_RETURN = tunneler + TUNNELER_TUNNEL_DAMAGE_CALL + 5,
          UNIT_X = (unitBase + UNIT_X) & 0xFFFFFFFF,
          UNIT_Y = (unitBase + UNIT_Y) & 0xFFFFFFFF,
          FILL_UNIT_ADDRESS = control + C.FILL_UNIT,
          FILL_FLAGS_ADDRESS = control + C.FILL_FLAGS,
          FILL_ADDRESS = fill,
          UNIT_OWNER = (unitBase + UNIT_OWNER) & 0xFFFFFFFF,
          UNIT_TYPE = (unitBase + UNIT_TYPE) & 0xFFFFFFFF,
          UNIT_STATE = (unitBase + UNIT_STATE) & 0xFFFFFFFF,
          UNIT_TILE = (unitBase + UNIT_TILE) & 0xFFFFFFFF,
          UNIT_PATH_LENGTH = (unitBase + UNIT_PATH_LENGTH) & 0xFFFFFFFF,
          CURRENT_UNIT_ADDRESS = currentUnit,
          DIAGNOSTICS_ADDRESS = control + C.DIAGNOSTICS,
          REPORT_ADDRESS = report,
          REPORT_PAD_ADDRESS = reportPad,
        })
        writeJump(walk, walkHook, 6)
      end

      -- Something friendly above the end of the tunnel: no hits, no demolition.
      if ROUTE.spareOn then
        local function spare(at, bytes, frames, size, spared)
          if not guardsHold(tunneler, { [at] = bytes }, "the tunnel's collapse") then
            error("The tunnel's collapse could not be verified.", 0)
          end
          writeJump(tunneler + at, core.allocateAssembly(templates.spare_target, {
            FRIEND_ADDRESS = ROUTE.friend,
            FRAMES = frames,
            UNIT_TILE = (unitBase + UNIT_TILE) & 0xFFFFFFFF,
            UNIT_OWNER = (unitBase + UNIT_OWNER) & 0xFFFFFFFF,
            SPARED_ADDRESS = tunneler + spared,
            RETURN_ADDRESS = tunneler + at + size,
          }), size)
        end
        spare(ROUTE.framesHook, { 0x0F, 0xBF, 0x86 }, 1, 7, ROUTE.framesDone)
        -- ... and of the tiles around it, whatever is friendly.
        if not guardsHold(tunneler, { [ROUTE.areaCall] = { 0xE8 } }, "the tunnel's area damage") then
          error("The tunnel's area damage could not be verified.", 0)
        end
        local outer = callTarget(tunneler + ROUTE.areaCall)
        if not guardsHold(outer, { [ROUTE.areaInner] = { 0xE8 } }, "the tunnel's area damage") then
          error("The tunnel's area damage could not be verified.", 0)
        end
        local area = callTarget(outer + ROUTE.areaInner)
        if not guardsHold(area, {
          [ROUTE.areaTile - 4] = { 0x8B, 0x74, 0x24, 0x34, 0x8B, 0x8C, 0xB5 },
          [ROUTE.areaNext] = { 0x8B, 0x44, 0x24, 0x20, 0xBF, 0x01, 0x00, 0x00, 0x00 },
        }, "the tunnel's area damage") then
          error("The tunnel's area damage could not be verified.", 0)
        end
        local sparing = core.allocate(8, true)
        local flagsOffset = core.readInteger(area + ROUTE.areaTile + 3)
        writeJump(area + ROUTE.areaTile, core.allocateAssembly(templates.spare_area_tile, {
          SPARING_ADDRESS = sparing,
          FRIEND_ADDRESS = ROUTE.friend,
          TILE_FLAGS_OFFSET = flagsOffset,
          NEXT_ADDRESS = area + ROUTE.areaNext,
          RETURN_ADDRESS = area + ROUTE.areaTile + 7,
        }), 7)
        local call = core.allocateAssembly(templates.spare_area_call, {
          SPARING_ADDRESS = sparing,
          AREA_DAMAGE_ADDRESS = outer,
        })
        local jump = jumpBytes(tunneler + ROUTE.areaCall, call, 5)
        jump[1] = 0xE8
        stage(tunneler + ROUTE.areaCall, jump)
        if not collapseOn then
          spare(TUNNELER_COLLAPSE_HOOK, { 0x8B, 0x86 }, 0, TUNNELER_COLLAPSE_HOOK_SIZE,
            TUNNELER_COLLAPSE_DONE)
        end
      end

      -- ... and what the collapse does to the thing it arrived under, before the tunnel
      -- behind it is queued to fall in. Without it the game demolishes the target.
      if collapseOn then
        local target = core.allocateAssembly(templates.collapse_target, {
          FRIEND_ADDRESS = ROUTE.friend,
          WALL_FAMILY = WALL_FAMILY_FLAGS,
          RESET_TILE_ADDRESS = callTarget(tunneler + TUNNELER_RESET_TILE_CALL),
          TILE_FLAGS_ADDRESS = tileFlags,
          BUILDING_TILE_ADDRESS = buildingTiles,
          CURRENT_UNIT_ADDRESS = currentUnit,
          DAMAGE_ADDRESS = control + C.COLLAPSE_DAMAGE,
          UNIT_TILE = (unitBase + UNIT_TILE) & 0xFFFFFFFF,
          UNIT_X = (unitBase + UNIT_X) & 0xFFFFFFFF,
          UNIT_Y = (unitBase + UNIT_Y) & 0xFFFFFFFF,
          UNIT_OWNER = (unitBase + UNIT_OWNER) & 0xFFFFFFFF,
          TILE_MAP_STATE_ADDRESS = tileMapState,
          PROCESS_DAMAGE_ADDRESS = processDamage,
          FAMILY_ACTIVE_ADDRESS = control + C.FAMILY_DAMAGE,
          FAMILY_READY_ADDRESS = control + C.FAMILY_READY,
          FILL_ADDRESS = fill,
          FILL_UNIT_ADDRESS = control + C.FILL_UNIT,
          FILL_FLAGS_ADDRESS = control + C.FILL_FLAGS,
          UNIT_PATH_LENGTH = (unitBase + UNIT_PATH_LENGTH) & 0xFFFFFFFF,
          RETURN_ADDRESS = tunneler + TUNNELER_COLLAPSE_DONE,
        })
        writeJump(tunneler + TUNNELER_COLLAPSE_HOOK, target, TUNNELER_COLLAPSE_HOOK_SIZE)
        targetReady = true
      end
    end

    local function prepareOverlay()
      require("overlay").install({
        guardsHold = guardsHold, readAddress = readAddress, callTarget = callTarget,
        writeJump = writeJump,
        tunneler = tunneler, currentUnit = currentUnit, onAddress = control + C.OVERLAY_ON,
        unitField = function(offset) return (unitBase + offset) & 0xFFFFFFFF end,
        UNIT_TYPE = UNIT_TYPE, UNIT_LOGICAL_STATE = UNIT_LOGICAL_STATE, UNIT_UID = UNIT_UID,
        UNIT_OWNER = UNIT_OWNER, UNIT_TILE = UNIT_TILE, UNIT_PREVIOUS_TILE = UNIT_PREVIOUS_TILE,
        UNIT_LADDER_Y = UNIT_LADDER_Y, UNIT_PATH_INDEX = UNIT_PATH_INDEX,
        UNIT_PATH_LENGTH = UNIT_PATH_LENGTH, UNIT_PATH_PLAN = UNIT_PATH_PLAN,
        UNIT_TYPE_TUNNELER = UNIT_TYPE_TUNNELER, UNIT_LOGICAL_ALIVE = UNIT_LOGICAL_ALIVE,
        liveHeight = readAddress(walk + DAMAGE_WALK_LIVE_HEIGHT_OPERAND),
        baseHeight = readAddress(walk + DAMAGE_WALK_BASE_HEIGHT_OPERAND),
        directions = readAddress(walk + DAMAGE_WALK_DIRECTIONS_OPERAND),
        yDeltas = readAddress(walk + DAMAGE_WALK_Y_DELTAS_OPERAND),
      })
    end

    local function prepareTargets()
      if not search then error("The target search could not be verified.", 0) end
      local targets = core.allocateAssembly(templates.tunnel_targets, {
        ENABLED_ADDRESS = control + C.TARGETS_ENABLED,
        GATE_OR_TOWER_ADDRESS = readAddress(tunneler + TUNNELER_GATE_TOWER_OPERAND),
        TYPE_LIMIT = BUILDING_TYPE_LIMIT,
        UNDER_ENABLED_ADDRESS = control + C.UNDER_BUILDINGS,
        KEEP_FIRST_TYPE = KEEP_FIRST_TYPE,
        KEEP_TYPE_SPAN = KEEP_TYPE_SPAN,
        ALLOW_ADDRESS = search + SEARCH_ALLOW,
        SKIP_ADDRESS = search + SEARCH_SKIP,
      })
      -- A tunnel may be aimed at stairs and at crenellations, not only at plain wall.
      if guardsHold(search, SEARCH_WALL_TEST_GUARD, "the search's own wall test") then
        stage(search + SEARCH_WALL_TEST_OPERAND, core.itob(WALL_FAMILY_FLAGS))
      end

      writeJump(search + SEARCH_BUILDING_TEST, targets, SEARCH_BUILDING_TEST_SIZE)

      local accept = core.allocateAssembly(templates.tunnel_accept, {
        AIM_MODE_ADDRESS = control + C.AIM_MODE,
        CAMP_BUILDING_ADDRESS = control + C.CAMP_BUILDING,
        ENABLED_ADDRESS = control + C.TARGETS_ENABLED,
        GATE_OR_TOWER_ADDRESS = readAddress(tunneler + TUNNELER_GATE_TOWER_OPERAND),
        TYPE_LIMIT = BUILDING_TYPE_LIMIT,
        BUILDING_STRIDE = SEARCH_STRIDE,
        BUILDING_TYPE_ADDRESS = readAddress(search + SEARCH_TYPE_OPERAND),
        RETURN_ADDRESS = search + SEARCH_ACCEPT_RETURN,
        SPREAD_ADDRESS = search + SEARCH_SPREAD,
      })
      writeJump(search + SEARCH_ACCEPT, accept, SEARCH_ACCEPT_SIZE)
    end

    local function unitField(offset)
      return (unitBase + offset) & 0xFFFFFFFF
    end
    local routePatches, redirect
    local algResult = retargetOn and search and readAddress(finder + FIND_RESULT_OPERAND) or 0
    if retargetOn then
      routePatches, redirect = prepare("Following up on tunnel breaches", function()
        if not (tunneler and ticks and search) then error("The tunnel route could not be verified.", 0) end
        local algX = readAddress(tunneler + TUNNELER_ALG_TARGET_X_OPERAND)
        local algY = readAddress(tunneler + TUNNELER_ALG_TARGET_Y_OPERAND)
        local setDestination = callTarget(tunneler + TUNNELER_SET_DESTINATION_CALL)
        local lines = control + C.LINES

        -- The filter every search runs through. It stays off - the game's own searches, the
        -- AI's included, never see it - except for the single run one of the routines below
        -- asks it for.
        if teamTable ~= nil and unitBase ~= nil and (campIds ~= nil or keepIds ~= nil) then
          anchor = core.allocateAssembly(templates.find_anchor, {
            ANCHOR_ID_ADDRESS = control + C.ANCHOR_ID,
            CAMP_BUILDING_ADDRESS = control + C.CAMP_BUILDING,
            ANCHOR_UNIT_ADDRESS = control + C.ANCHOR_UNIT,
            ANCHOR_FROM_ADDRESS = control + C.ANCHOR_FROM,
            ANCHOR_TO_ADDRESS = control + C.ANCHOR_TO,
            ANCHOR_BEST_ADDRESS = control + C.ANCHOR_BEST,
            ANCHOR_X_ADDRESS = control + C.ANCHOR_X,
            ANCHOR_Y_ADDRESS = control + C.ANCHOR_Y,
            CAMP_X_ADDRESS = control + C.CAMP_X,
            CAMP_Y_ADDRESS = control + C.CAMP_Y,
            TEAMS_ADDRESS = teamTable,
            PLAYER_COUNT = PLAYER_COUNT,
            PLAYER_STRIDE = PLAYER_STRIDE,
            BUILDING_STRIDE = SEARCH_STRIDE,
            KEEP_IDS_ADDRESS = keepIds or campIds,
            CAMP_IDS_ADDRESS = campIds or keepIds,
            BUILDING_X = (buildingBase + BUILDING_X) & 0xFFFFFFFF,
            BUILDING_Y = (buildingBase + BUILDING_Y) & 0xFFFFFFFF,
            UNIT_X = (unitBase + UNIT_X) & 0xFFFFFFFF,
            UNIT_Y = (unitBase + UNIT_Y) & 0xFFFFFFFF,
            UNIT_OWNER = (unitBase + UNIT_OWNER) & 0xFFFFFFFF,
            UNIT_SIEGE_TARGET = (unitBase + UNIT_SIEGE_TARGET) & 0xFFFFFFFF,
          })
        end
        -- ... and what stands in for it when those tables were not found: "no camp".
        local anchorStub = core.allocateAssembly(templates.no_anchor, {
          ANCHOR_BEST_ADDRESS = control + C.ANCHOR_BEST,
        })

        local filter = core.allocateAssembly(templates.aim_filter, {
          STOCKPILE = ROUTE.stockpileFlag,
          TILE_FLAGS_ADDRESS = tileFlags,
          BUILDING_TILE_ADDRESS = buildingTiles,
          CAMP_BUILDING_ADDRESS = control + C.CAMP_BUILDING,
          TICKS_ADDRESS = ticks,
          REFUSED_ADDRESS = control + C.REFUSED,
          REFUSED_END_ADDRESS = control + C.REFUSED + ROUTE.refused * 8,
          AIM_MODE_ADDRESS = control + C.AIM_MODE,
          AIM_PIN_ADDRESS = control + C.AIM_PIN,
          AIM_FROM_X_ADDRESS = control + C.AIM_FROM_X,
          AIM_FROM_Y_ADDRESS = control + C.AIM_FROM_Y,
          AIM_DIR_X_ADDRESS = control + C.AIM_DIR_X,
          AIM_DIR_Y_ADDRESS = control + C.AIM_DIR_Y,
          AIM_DIR_LENGTH_ADDRESS = control + C.AIM_DIR_LENGTH,
          RESULT_TILE = SEARCH_RESULT_TILE,
          RESULT_Y = SEARCH_RESULT_Y,
          RESULT_X = SEARCH_RESULT_X,
          SPREAD_ADDRESS = search + SEARCH_SPREAD,
          RETURN_ADDRESS = search + SEARCH_TAKE_IT_DONE,
        })
        writeJump(search + SEARCH_TAKE_IT, filter, SEARCH_TAKE_IT_SIZE)

        local lineSearch = core.allocateAssembly(templates.line_search, {
          AIM_FROM_X_ADDRESS = control + C.AIM_FROM_X,
          AIM_FROM_Y_ADDRESS = control + C.AIM_FROM_Y,
          AIM_RANGE_ADDRESS = control + C.AIM_RANGE,
          AIM_SIEGE_ADDRESS = control + C.AIM_SIEGE,
          AIM_OWNER_ADDRESS = control + C.AIM_OWNER,
          AIM_MODE_ADDRESS = control + C.AIM_MODE,
          PATH_STATE_ADDRESS = readAddress(finder + FIND_PATH_STATE_OPERAND),
          SEARCH_ADDRESS = search,
          ALG_RESULT_ADDRESS = algResult,
          TICKS_ADDRESS = ticks,
          SEARCH_TICK_ADDRESS = control + C.SEARCH_TICK,
        })
        local stands = core.allocateAssembly(templates.stands, {
          STOCKPILE = ROUTE.stockpileFlag,
          TILE_FLAGS_ADDRESS = tileFlags,
          BUILDING_TILE_ADDRESS = buildingTiles,
          WALL_FAMILY = WALL_FAMILY_FLAGS,
        })
        local recordOf = core.allocateAssembly(templates.record_of, {
          AIM_UNIT_ADDRESS = control + C.AIM_UNIT,
          UNIT_UID = unitField(UNIT_UID),
          RECORDS_ADDRESS = records,
          RECORDS_END_ADDRESS = records + RECORD_COUNT * RECORD_SIZE,
          RING_CURSOR_ADDRESS = control + C.RING_CURSOR,
          RECORD_ADDRESS = control + C.RECORD,
        })
        local newLine = core.allocateAssembly(templates.new_line, {
          ORIGINS_ADDRESS = control + C.ORIGINS,
          AIM_FROM_X_ADDRESS = control + C.AIM_FROM_X,
          AIM_FROM_Y_ADDRESS = control + C.AIM_FROM_Y,
          AIM_OWNER_ADDRESS = control + C.AIM_OWNER,
          ROUTES_ADDRESS = control + C.ROUTES,
          ROUTE_SIZE = ROUTE.size,
          LINE_ADDRESS = lines,
          STANDS_ADDRESS = stands,
          ALG_RESULT_ADDRESS = algResult,
          ALG_TARGET_X_ADDRESS = algX,
          ALG_TARGET_Y_ADDRESS = algY,
          TICKS_ADDRESS = ticks,
          RECORD_ADDRESS = control + C.RECORD,
        })

        -- A line's route to the campfire, and its front. Without the map's rows or a search
        -- that looks the way it should, no route is ever laid out and a line whose target is
        -- down falls back on the search towards the campfire.
        local routeBuild, followRoute
        local routesOk = walkReady and rowTable ~= nil and anchor ~= nil
          and guardsHold(search, ROUTE.guards, "the search's own maps")
        if routesOk then
          local routeWalk = core.allocateAssembly(templates.route_walk, {
            END_RADIUS = ROUTE.endRadius,
            CAMP_X_ADDRESS = control + C.CAMP_X,
            CAMP_Y_ADDRESS = control + C.CAMP_Y,
            MAP_LIMIT = MAP_LIMIT,
            WALK_X_ADDRESS = control + C.WALK_X,
            WALK_Y_ADDRESS = control + C.WALK_Y,
            ROW_TABLE_ADDRESS = rowTable,
            FLAG_MAP_ADDRESS = readAddress(search + ROUTE.flagMapOperand),
            ROUTE_GEN_ADDRESS = control + C.ROUTE_GEN,
            ROUTE_BEST_ADDRESS = control + C.ROUTE_BEST,
            ROUTE_X_ADDRESS = control + C.ROUTE_X,
            ROUTE_Y_ADDRESS = control + C.ROUTE_Y,
            ROUTE_FOUND_ADDRESS = control + C.ROUTE_FOUND,
            DISTANCE_MAP_ADDRESS = readAddress(search + SEARCH_DISTANCE_OPERAND),
            TILE_FLAGS_ADDRESS = tileFlags,
            WALL_FAMILY = WALL_FAMILY_FLAGS,
            STOCKPILE = ROUTE.stockpileFlag,
            WALL_OWNER_ADDRESS = readAddress(search + ROUTE.wallOwnerOperand),
            BUILDING_TILE_ADDRESS = buildingTiles,
            BUILDING_STRIDE = SEARCH_STRIDE,
            BUILDING_TYPE = (buildingBase + BUILDING_TYPE) & 0xFFFFFFFF,
            BUILDING_OWNER = (buildingBase + ROUTE.buildingOwner) & 0xFFFFFFFF,
            TYPE_LIMIT = BUILDING_TYPE_LIMIT,
            GATE_OR_TOWER_ADDRESS = readAddress(tunneler + TUNNELER_GATE_TOWER_OPERAND),
            AIM_OWNER_ADDRESS = control + C.AIM_OWNER,
            TEAMS_ADDRESS = teamTable,
            FOUND_MAX = ROUTE.found,
            ROUTE_TEMP_ADDRESS = control + C.ROUTE_TEMP,
            DIRECTIONS_ADDRESS = readAddress(walk + DAMAGE_WALK_DIRECTIONS_OPERAND),
            X_DELTAS_ADDRESS = readAddress(walk + DAMAGE_WALK_X_DELTAS_OPERAND),
            Y_DELTAS_ADDRESS = readAddress(walk + DAMAGE_WALK_Y_DELTAS_OPERAND),
            ROUTE_ENTRIES = ROUTE.entries,
            PATH_FOUND_ADDRESS = control + C.PATH_FOUND,
            PATH_MAX = ROUTE.pathMax,
            PATH_TEMP_ADDRESS = control + C.PATH_TEMP,
            PATH_OFFSET = ROUTE.pathOffset,
          })
          routeBuild = core.allocateAssembly(templates.route_build, {
            AIM_UNIT_ADDRESS = control + C.AIM_UNIT,
            ANCHOR_UNIT_ADDRESS = control + C.ANCHOR_UNIT,
            ANCHOR_ADDRESS = anchor,
            AIM_FROM_X_ADDRESS = control + C.AIM_FROM_X,
            AIM_FROM_Y_ADDRESS = control + C.AIM_FROM_Y,
            AIM_RANGE_ADDRESS = control + C.AIM_RANGE,
            CAMP_X_ADDRESS = control + C.CAMP_X,
            CAMP_Y_ADDRESS = control + C.CAMP_Y,
            ROUTE_SLACK = ROUTE.slack,
            ROUTE_REACH = ROUTE.reach,
            AIM_MODE_ADDRESS = control + C.AIM_MODE,
            SEARCHED_ADDRESS = control + C.SEARCHED,
            LINE_SEARCH_ADDRESS = lineSearch,
            PATH_STATE_ADDRESS = readAddress(finder + FIND_PATH_STATE_OPERAND),
            ROUTE_GEN_ADDRESS = control + C.ROUTE_GEN,
            ROUTE_WALK_ADDRESS = routeWalk,
            DIAGNOSTICS_ADDRESS = control + C.DIAGNOSTICS,
            REPORT_ADDRESS = report,
            REPORT_PAD_ADDRESS = reportPad,
            AIM_OWNER_ADDRESS = control + C.AIM_OWNER,
          })
          followRoute = core.allocateAssembly(templates.follow_route, {
            STANDS_ADDRESS = stands,
            TICKS_ADDRESS = ticks,
            CLAIM_TICKS = ROUTE.claimSeconds * TICKS_PER_SECOND,
            FOLLOW_AT_ADDRESS = control + C.FOLLOW_AT,
            FOLLOW_FIRST_ADDRESS = control + C.FOLLOW_FIRST,
            FOLLOW_PICK_ADDRESS = control + C.FOLLOW_PICK,
            AIM_RANGE_ADDRESS = control + C.AIM_RANGE,
            LINE_ADDRESS = lines,
            ROUTE_SIZE = ROUTE.size,
            ROUTES_ADDRESS = control + C.ROUTES,
            PATH_OFFSET = ROUTE.pathOffset,
            PATH_STATE_ADDRESS = readAddress(finder + FIND_PATH_STATE_OPERAND),
            SEARCH_NUMBER_LIMIT = ROUTE.searchNumberLimit,
            ROUTE_GEN_ADDRESS = control + C.ROUTE_GEN,
            DISTANCE_MAP_ADDRESS = readAddress(search + SEARCH_DISTANCE_OPERAND),
            FLAG_MAP_ADDRESS = readAddress(search + ROUTE.flagMapOperand),
            ALG_RESULT_ADDRESS = algResult,
            ALG_TARGET_X_ADDRESS = algX,
            ALG_TARGET_Y_ADDRESS = algY,
          })

          -- A tunnel collapses under the first enemy fortification it comes to.
          if guardsHold(tunneler, { [ROUTE.travelHook - 2] = { 0x85, 0xC0, 0x0F, 0x84 } },
              "the tunneler's travel test") then
            local crossing = core.allocateAssembly(templates.crossing, {
              ARRIVED_ADDRESS = tunneler + TUNNELER_ARRIVED_HOOK,
              NOT_ARRIVED_ADDRESS = jumpTarget(tunneler + ROUTE.travelHook),
              ENABLED_ADDRESS = control + C.RETARGET_ENABLED,
              CURRENT_UNIT_ADDRESS = currentUnit,
              UNIT_TILE = unitField(UNIT_TILE),
              UNIT_OWNER = unitField(UNIT_OWNER),
              UNIT_X = unitField(UNIT_X),
              UNIT_Y = unitField(UNIT_Y),
              UNIT_DEST_X = unitField(UNIT_DEST_X),
              UNIT_DEST_Y = unitField(UNIT_DEST_Y),
              UNIT_DEST_TILE = unitField(UNIT_DEST_TILE),
              UNIT_UID = unitField(UNIT_UID),
              UNIT_PATH_INDEX = unitField(UNIT_PATH_INDEX),
              UNIT_PATH_LENGTH = unitField(UNIT_PATH_LENGTH),
              UNIT_MOVE_STATUS = unitField(UNIT_MOVE_STATUS),
              TILE_FLAGS_ADDRESS = tileFlags,
              WALL_FAMILY = WALL_FAMILY_FLAGS,
              STOCKPILE = ROUTE.stockpileFlag,
              WALL_OWNER_ADDRESS = readAddress(search + ROUTE.wallOwnerOperand),
              BUILDING_TILE_ADDRESS = buildingTiles,
              BUILDING_STRIDE = SEARCH_STRIDE,
              BUILDING_TYPE = (buildingBase + BUILDING_TYPE) & 0xFFFFFFFF,
              BUILDING_OWNER = (buildingBase + ROUTE.buildingOwner) & 0xFFFFFFFF,
              TYPE_LIMIT = BUILDING_TYPE_LIMIT,
              GATE_OR_TOWER_ADDRESS = readAddress(tunneler + TUNNELER_GATE_TOWER_OPERAND),
              TEAMS_ADDRESS = teamTable,
              RECORDS_ADDRESS = records,
              RECORDS_END_ADDRESS = records + RECORD_COUNT * RECORD_SIZE,
              LINE_ADDRESS = lines,
              ROUTE_SIZE = ROUTE.size,
              ROUTES_ADDRESS = control + C.ROUTES,
              TICKS_ADDRESS = ticks,
              CLAIM_TICKS = ROUTE.claimSeconds * TICKS_PER_SECOND,
            })
            writeJump(tunneler + ROUTE.travelHook, crossing, 6)
          end
        else
          routeBuild = core.allocateCode({ 0xC7, 0x06, 0x02, 0x00, 0x00, 0x00, 0xC3 })  -- state 2
          followRoute = core.allocateCode({ 0x31, 0xC0, 0xC3 })                        -- search
        end
        local lineFront = core.allocateAssembly(templates.line_front, {
          STANDS_ADDRESS = stands,
          LINE_ADDRESS = lines,
          ROUTE_SIZE = ROUTE.size,
          ROUTES_ADDRESS = control + C.ROUTES,
          ROUTE_CURRENT_ADDRESS = control + C.ROUTE_CURRENT,
          ROUTE_BUILD_ADDRESS = routeBuild,
          SEARCHED_ADDRESS = control + C.SEARCHED,
        })
        local aimAtLine = core.allocateAssembly(templates.aim_at_line, {
          AIM_FROM_X_ADDRESS = control + C.AIM_FROM_X,
          AIM_FROM_Y_ADDRESS = control + C.AIM_FROM_Y,
          PIN_SLACK = ROUTE.pinSlack,
          AIM_RANGE_ADDRESS = control + C.AIM_RANGE,
          AIM_PIN_ADDRESS = control + C.AIM_PIN,
          AIM_MODE_ADDRESS = control + C.AIM_MODE,
          SEARCHED_ADDRESS = control + C.SEARCHED,
          LINE_SEARCH_ADDRESS = lineSearch,
        })

        -- Laying the next leg while keeping the tunnel one piece.
        local extend = core.allocateAssembly(templates.extend_plan, {
          QUIET_ADDRESS = control + C.QUIET,
          EXTEND_FULL_ADDRESS = control + C.EXTEND_FULL,
          AIM_UNIT_ADDRESS = control + C.AIM_UNIT,
          UNIT_PATH_INDEX = unitField(UNIT_PATH_INDEX),
          UNIT_PATH_LENGTH = unitField(UNIT_PATH_LENGTH),
          UNIT_PATH_PLAN = unitField(UNIT_PATH_PLAN),
          UNIT_LADDER_X = unitField(UNIT_LADDER_X),
          UNIT_LADDER_Y = unitField(UNIT_LADDER_Y),
          UNIT_PREVIOUS_TILE = unitField(UNIT_PREVIOUS_TILE),
          UNIT_MOVE_STATUS = unitField(UNIT_MOVE_STATUS),
          UNIT_SELECTABLE = unitField(UNIT_SELECTABLE),
          SAVE_LADDER_X_ADDRESS = control + C.SAVE_LADDER_X,
          SAVE_LADDER_Y_ADDRESS = control + C.SAVE_LADDER_Y,
          SAVE_PREVIOUS_ADDRESS = control + C.SAVE_PREVIOUS,
          PLAN_BUFFER_ADDRESS = control + C.PLAN_BUFFER,
          PLAN_STEPS = PLAN_STEPS,
          ALG_TARGET_X_ADDRESS = algX,
          ALG_TARGET_Y_ADDRESS = algY,
          CURRENT_UNIT_ADDRESS = currentUnit,
          UNITS_STATE_ADDRESS = unitsState,
          SET_DESTINATION_ADDRESS = setDestination,
        })

        -- Sending a tunnel on from empty ground.
        -- The search in the cone towards the enemy's campfire.
        local aimCone = core.allocateAssembly(templates.aim_cone, {
          ANCHOR_ADDRESS = anchor or anchorStub,
          ANCHOR_UNIT_ADDRESS = control + C.ANCHOR_UNIT,
          CAMP_X_ADDRESS = control + C.CAMP_X,
          CAMP_Y_ADDRESS = control + C.CAMP_Y,
          AIM_DIR_X_ADDRESS = control + C.AIM_DIR_X,
          AIM_DIR_Y_ADDRESS = control + C.AIM_DIR_Y,
          AIM_DIR_LENGTH_ADDRESS = control + C.AIM_DIR_LENGTH,
          AIM_FROM_X_ADDRESS = control + C.AIM_FROM_X,
          AIM_FROM_Y_ADDRESS = control + C.AIM_FROM_Y,
          SEARCHED_ADDRESS = control + C.SEARCHED,
          AIM_MODE_ADDRESS = control + C.AIM_MODE,
          LINE_SEARCH_ADDRESS = lineSearch,
        })

        -- Whose target each tunnel is dug at, for when that player dies on the way.
        if not guardsHold(tunneler, ROUTE.watch.guards, "the player data") then
          error("The player data could not be verified.", 0)
        end
        local playerData = (readAddress(tunneler + ROUTE.watch.armyOperand) - ROUTE.watch.armySize) & 0xFFFFFFFF
        local targetOwners = core.allocate(ROUTE.watch.units * 8, true)
        layout.owners, layout.ownerSlots = targetOwners, ROUTE.watch.units
        local lordAlive = core.allocateAssembly(templates.lord_alive, {
          PLAYER_STRIDE = PLAYER_STRIDE,
          LORD_ADDRESS = playerData + ROUTE.lord,
          LORD_UID_ADDRESS = playerData + ROUTE.lordUid,
          UNIT_LOGICAL = unitField(UNIT_LOGICAL_STATE),
          UNIT_UID = unitField(UNIT_UID),
        })
        local noteTarget = core.allocateAssembly(templates.note_target, {
          CURRENT_UNIT_ADDRESS = currentUnit,
          UNIT_SLOTS = ROUTE.watch.units,
          OWNERS_ADDRESS = targetOwners,
          UNIT_UID = unitField(UNIT_UID),
          ALG_RESULT_ADDRESS = algResult,
          BUILDING_TILE_ADDRESS = buildingTiles,
          BUILDING_STRIDE = SEARCH_STRIDE,
          BUILDING_OWNER_ADDRESS = (buildingBase + ROUTE.buildingOwner) & 0xFFFFFFFF,
          TILE_FLAGS_ADDRESS = tileFlags,
          WALL_FAMILY = WALL_FAMILY_FLAGS,
          WALL_OWNER_ADDRESS = readAddress(search + ROUTE.wallOwnerOperand),
          LORD_ALIVE_ADDRESS = lordAlive,
        })

        local redirect = core.allocateAssembly(templates.redirect, {
          SEARCHED_ADDRESS = control + C.SEARCHED,
          SEARCH_TICK_ADDRESS = control + C.SEARCH_TICK,
          STEP_WINDOW = ROUTE.stepSeconds * TICKS_PER_SECOND * 4,
          EXTEND_FULL_ADDRESS = control + C.EXTEND_FULL,
          REFUSED_CURSOR_ADDRESS = control + C.REFUSED_CURSOR,
          REFUSED_TICKS = ROUTE.refusedSeconds * TICKS_PER_SECOND,
          FAIL_SPOT_ADDRESS = control + C.FAIL_SPOT,
          FAIL_UNTIL_ADDRESS = control + C.FAIL_UNTIL,
          WAIT_TICKS = ROUTE.waitSeconds * TICKS_PER_SECOND,
          LINE_ADDRESS = lines,
          ROUTE_SIZE = ROUTE.size,
          ROUTES_ADDRESS = control + C.ROUTES,
          REFUSED_ADDRESS = control + C.REFUSED,
          REFUSED_END_ADDRESS = control + C.REFUSED + ROUTE.refused * 8,
          CURRENT_UNIT_ADDRESS = currentUnit,
          AIM_UNIT_ADDRESS = control + C.AIM_UNIT,
          RECORD_OF_ADDRESS = recordOf,
          RECORD_ADDRESS = control + C.RECORD,
          REDIRECT_HOW_ADDRESS = control + C.REDIRECT_HOW,
          MAX_ADDRESS = control + C.RETARGET_MAX,
          DIG_RANGE = ROUTE.digRange,
          UNIT_WORKPLACE = unitField(UNIT_WORKPLACE),
          BUILDING_STRIDE = SEARCH_STRIDE,
          BUILDING_SOME_X = (buildingBase + BUILDING_SOME_X) & 0xFFFFFFFF,
          BUILDING_SOME_Y = (buildingBase + BUILDING_SOME_Y) & 0xFFFFFFFF,
          UNIT_OWNER = unitField(UNIT_OWNER),
          UNIT_SIEGE_TARGET = unitField(UNIT_SIEGE_TARGET),
          UNIT_X = unitField(UNIT_X),
          UNIT_Y = unitField(UNIT_Y),
          UNIT_TILE = unitField(UNIT_TILE),
          AIM_OWNER_ADDRESS = control + C.AIM_OWNER,
          AIM_SIEGE_ADDRESS = control + C.AIM_SIEGE,
          RANGE_ADDRESS = control + C.RETARGET_RANGE,
          AIM_RANGE_ADDRESS = control + C.AIM_RANGE,
          AIM_FROM_X_ADDRESS = control + C.AIM_FROM_X,
          AIM_FROM_Y_ADDRESS = control + C.AIM_FROM_Y,
          TICKS_ADDRESS = ticks,
          STANDS_ADDRESS = stands,
          LINE_FRONT_ADDRESS = lineFront,
          ROUTE_CURRENT_ADDRESS = control + C.ROUTE_CURRENT,
          FOLLOW_ROUTE_ADDRESS = followRoute,
          AIM_AT_LINE_ADDRESS = aimAtLine,
          AIM_MODE_ADDRESS = control + C.AIM_MODE,
          AIM_CONE_ADDRESS = aimCone,
          LINE_SEARCH_ADDRESS = lineSearch,
          NEW_LINE_ADDRESS = newLine,
          LINE_LIFETIME = LINE_LIFETIME_SECONDS * TICKS_PER_SECOND,
          ALG_RESULT_ADDRESS = algResult,
          ALG_TARGET_X_ADDRESS = algX,
          ALG_TARGET_Y_ADDRESS = algY,
          EXTEND_ADDRESS = extend,
        })

        -- What the refused-path report reads: the separate-area map, out of
        -- setDestinationForUnit's own `movsx edx, word [eax*2 + areas]` (a zeroed stand-in if
        -- that is not where it was), and the trace failures counted so far.
        local pathState = readAddress(finder + FIND_PATH_STATE_OPERAND)
        local areaMap = guardsHold(setDestination, { [ROUTE.destinationArea - 4] = { 0x0F, 0xBF, 0x14, 0x45 } },
            "the route search's area map")
          and readAddress(setDestination + ROUTE.destinationArea)
          or core.allocate(ROUTE.mapTiles * 2, true)
        local traceFails = core.allocate(4, true)

        -- Which lines a tunnel starting here may join.
        local joinNear = core.allocateAssembly(templates.join_near, {
          JOIN_DISTANCE_ADDRESS = control + C.JOIN_DISTANCE,
          LINE_ADDRESS = lines,
          ORIGINS_ADDRESS = control + C.ORIGINS,
          AIM_FROM_X_ADDRESS = control + C.AIM_FROM_X,
          AIM_FROM_Y_ADDRESS = control + C.AIM_FROM_Y,
        })

        -- The first target: lines, over the game's own answer.
        local firstAim = core.allocateAssembly(templates.place_aim, {
          JOIN_NEAR_ADDRESS = joinNear,
          AIM_MODE_ADDRESS = control + C.AIM_MODE,
          PATH_STATE_ADDRESS = pathState,
          TRACE_FAILS_ADDRESS = traceFails,
          OURS_ADDRESS = control + C.OURS,
          QUIET_ADDRESS = control + C.QUIET,
          FIND_TARGET_ADDRESS = finder,
          RETARGET_ENABLED_ADDRESS = control + C.RETARGET_ENABLED,
          SEARCH_TICK_ADDRESS = control + C.SEARCH_TICK,
          SAVED_ENTRANCE_ADDRESS = control + C.SAVED_ENTRANCE,
          SAVED_COUNTER_ADDRESS = control + C.SAVED_COUNTER,
          COUNTER_ADDRESS = readAddress(finder + ROUTE.findCounterOperand),
          STEP_WINDOW = ROUTE.stepSeconds * TICKS_PER_SECOND * 4,
          ALG_RESULT_ADDRESS = algResult,
          ALG_TARGET_X_ADDRESS = algX,
          ALG_TARGET_Y_ADDRESS = algY,
          GAME_TILE_ADDRESS = control + C.GAME_TILE,
          GAME_X_ADDRESS = control + C.GAME_X,
          GAME_Y_ADDRESS = control + C.GAME_Y,
          CURRENT_UNIT_ADDRESS = currentUnit,
          AIM_UNIT_ADDRESS = control + C.AIM_UNIT,
          UNIT_OWNER = unitField(UNIT_OWNER),
          UNIT_SIEGE_TARGET = unitField(UNIT_SIEGE_TARGET),
          UNIT_WORKPLACE = unitField(UNIT_WORKPLACE),
          AIM_OWNER_ADDRESS = control + C.AIM_OWNER,
          AIM_SIEGE_ADDRESS = control + C.AIM_SIEGE,
          RANGE_ADDRESS = control + C.RETARGET_RANGE,
          AIM_RANGE_ADDRESS = control + C.AIM_RANGE,
          BUILDING_STRIDE = SEARCH_STRIDE,
          BUILDING_SOME_X = (buildingBase + BUILDING_SOME_X) & 0xFFFFFFFF,
          BUILDING_SOME_Y = (buildingBase + BUILDING_SOME_Y) & 0xFFFFFFFF,
          AIM_FROM_X_ADDRESS = control + C.AIM_FROM_X,
          AIM_FROM_Y_ADDRESS = control + C.AIM_FROM_Y,
          RECORD_OF_ADDRESS = recordOf,
          RECORD_ADDRESS = control + C.RECORD,
          LINE_ADDRESS = lines,
          TICKS_ADDRESS = ticks,
          LINE_FRONT_ADDRESS = lineFront,
          AIM_AT_LINE_ADDRESS = aimAtLine,
          SEARCHED_ADDRESS = control + C.SEARCHED,
          LINE_SEARCH_ADDRESS = lineSearch,
          VANILLA_RANGE = ROUTE.digRange,
          LINE_LIFETIME = LINE_LIFETIME_SECONDS * TICKS_PER_SECOND,
          NEW_LINE_ADDRESS = newLine,
          DIAGNOSTICS_ADDRESS = control + C.DIAGNOSTICS,
          REPORT_ADDRESS = report,
          REPORT_PAD_ADDRESS = reportPad,
          RETURN_ADDRESS = tunneler + TUNNELER_FIND_TARGET_CALL + 5,
        })
        writeJump(tunneler + TUNNELER_FIND_TARGET_CALL, firstAim, 5)

        -- ... and the net under it, should a line's path refuse to lay.
        local net = core.allocateAssembly(templates.place_net, {
          NOTE_ADDRESS = noteTarget,
          OURS_ADDRESS = control + C.OURS,
          QUIET_ADDRESS = control + C.QUIET,
          AIM_RANGE_ADDRESS = control + C.AIM_RANGE,
          VANILLA_RANGE = ROUTE.digRange,
          LINE_SEARCH_ADDRESS = lineSearch,
          GAME_TILE_ADDRESS = control + C.GAME_TILE,
          GAME_X_ADDRESS = control + C.GAME_X,
          GAME_Y_ADDRESS = control + C.GAME_Y,
          CURRENT_UNIT_ADDRESS = currentUnit,
          UNITS_STATE_ADDRESS = unitsState,
          SET_DESTINATION_ADDRESS = setDestination,
          DIAGNOSTICS_ADDRESS = control + C.DIAGNOSTICS,
          REPORT_ADDRESS = report,
          REPORT_PAD_ADDRESS = reportPad,
          GIVE_UP_ADDRESS = tunneler + TUNNELER_PATH_GIVE_UP,
          LAID_ADDRESS = tunneler + TUNNELER_PATH_LAID,
          TAIL_ADDRESS = tunneler + TUNNELER_TAIL,
          AIM_MODE_ADDRESS = control + C.AIM_MODE,
          RETARGET_ENABLED_ADDRESS = control + C.RETARGET_ENABLED,
          ALG_RESULT_ADDRESS = algResult,
          TILE_FLAGS_ADDRESS = tileFlags,
          BUILDING_TILE_ADDRESS = buildingTiles,
          AREA_MAP_ADDRESS = areaMap,
          DISTANCE_MAP_ADDRESS = readAddress(search + SEARCH_DISTANCE_OPERAND),
          FLAG_MAP_ADDRESS = readAddress(search + ROUTE.flagMapOperand),
          PATH_STATE_ADDRESS = pathState,
          TRACE_FAILS_ADDRESS = traceFails,
          UNIT_TILE = unitField(UNIT_TILE),
          UNIT_STATE = unitField(UNIT_STATE),
          UNIT_WORKPLACE = unitField(UNIT_WORKPLACE),
          BUILDING_STRIDE = SEARCH_STRIDE,
          COUNTER_ADDRESS = readAddress(finder + ROUTE.findCounterOperand),
          REFUSED_CURSOR_ADDRESS = control + C.REFUSED_CURSOR,
          REFUSED_TICKS = ROUTE.refusedSeconds * TICKS_PER_SECOND,
          REFUSED_ADDRESS = control + C.REFUSED,
          REFUSED_END_ADDRESS = control + C.REFUSED + ROUTE.refused * 8,
          TICKS_ADDRESS = ticks,
        })
        writeJump(tunneler + TUNNELER_PATH_HOOK, net, TUNNELER_PATH_HOOK_SIZE)
        -- Failed traces from a trial route must not rebuild the whole map.
        local traceFailed = scanOptional(ROUTE.traceFailed.aob, "the path trace's failure branch")
        if not traceFailed
            or not guardsHold(traceFailed, ROUTE.traceFailed.guards, "the path trace's failure branch") then
          error("The path trace's failure branch could not be verified.", 0)
        end
        local quiet = core.allocateAssembly(templates.quiet_trace, {
          QUIET_ADDRESS = control + C.QUIET,
          PLAN_LENGTH_FIELD = readInteger(traceFailed + ROUTE.traceFailed.planLengthOperand),
          DONE_ADDRESS = traceFailed + ROUTE.traceFailed.done,
          RETURN_ADDRESS = traceFailed + ROUTE.traceFailed.hookSize,
        })
        writeJump(traceFailed, quiet, ROUTE.traceFailed.hookSize)
        prepareTargets()
        if not setting(config, "retarget", "stop_when_dead") then return redirect end
        return core.allocateAssembly(templates.redirect_gate, {
          CURRENT_UNIT_ADDRESS = currentUnit,
          UNIT_SLOTS = ROUTE.watch.units,
          UNIT_UID = unitField(UNIT_UID),
          OWNERS_ADDRESS = targetOwners,
          AIM_UNIT_ADDRESS = control + C.AIM_UNIT,
          LORD_ALIVE_ADDRESS = lordAlive,
          RECORD_OF_ADDRESS = recordOf,
          REDIRECT_HOW_ADDRESS = control + C.REDIRECT_HOW,
          REDIRECT_ADDRESS = redirect,
          NOTE_ADDRESS = noteTarget,
        })
      end)
    end

    local collapsePatches, overlayPatches
    if collapseWanted or routePatches then
      local reason
      collapsePatches, reason = buildPatches(prepareCollapse)
      if collapseWanted and not collapsePatches then
        log(ERROR, "Tunnel collapse changes are off. " .. tostring(reason))
      end
      if overlayOn and collapsePatches then
        overlayPatches = prepare("The tunnel mark", prepareOverlay)
        if not overlayPatches then writeInteger(control + C.OVERLAY_ON, 0) end
      end
      if collapseWanted then
        if collapseOn or terrainOn or spreadOn or entranceLostOn or ROUTE.spareOn or overlayPatches then
          collapseReady = publish("Tunnel collapse changes", collapsePatches)
          if not collapseReady then collapsePatches = nil end
        end
      end
      if routePatches and not collapsePatches then
        routePatches, redirect = nil, nil
        log(ERROR, "Following up on tunnel breaches is off. "
          .. (reason and tostring(reason) or "The tunnel collapse queue is unavailable."))
      end
    end

    local denialPatches
    if denialOn then
      denialPatches = prepare("Blocking construction over tunnel breaches", function()
        if not (tunneler and ticks and teamSite and enemySite
            and guardsHold(enemySite, ENEMY_GUARDS, "the build denial check")) then
          error("The placement check and tunnel arrival could not be verified.", 0)
        end
        local check = core.allocateAssembly(templates.denial_check, {
          TICKS_ADDRESS = ticks,
          LAST_TICK_ADDRESS = control + C.LAST_TICK,
          ENABLED_ADDRESS = control + C.DENIAL_ENABLED,
          SCRATCH_ADDRESS = control + C.SCRATCH,
          DIAGNOSTICS_ADDRESS = control + C.DIAGNOSTICS,
          REPORT_ADDRESS = report,
          REPORT_PAD_ADDRESS = reportPad,
          LAST_REPORT_TICK_ADDRESS = control + C.LAST_REPORT_TICK,
          MINE_ADDRESS = control + C.MINE,
          MINE_TICK_ADDRESS = control + C.MINE_TICK,
          REPORT_GAP = TICKS_PER_SECOND,
          ZONES_ADDRESS = zones,
          ZONES_END_ADDRESS = zones + ZONE_COUNT * ZONE_SIZE,
          TEAMS_ADDRESS = readAddress(teamSite + OFFSET_PLAYER_TEAMS),
          RETURN_ADDRESS = enemySite + ENEMY_HOOK + ENEMY_HOOK_SIZE,
        })
        writeJump(enemySite + ENEMY_HOOK, check, ENEMY_HOOK_SIZE)
      end)
    end

    local routingReady
    if tunneler and ticks and (denialPatches or routePatches or diagnosticsOn) then
      routingReady = install("Tunnel arrival and routing", function()
        local arrival = core.allocateAssembly(templates.arrival, {
          FRIEND_ADDRESS = ROUTE.friend,
          FAIL_SPOT_ADDRESS = control + C.FAIL_SPOT,
          FAIL_UNTIL_ADDRESS = control + C.FAIL_UNTIL,
          UNIT_PATH_LENGTH = unitField(UNIT_PATH_LENGTH),
          CURRENT_UNIT_ADDRESS = currentUnit,
          UNIT_TILE = unitField(UNIT_TILE),
          UNIT_X = unitField(UNIT_X),
          UNIT_Y = unitField(UNIT_Y),
          UNIT_OWNER = unitField(UNIT_OWNER),
          TILE_FLAGS_ADDRESS = tileFlags,
          BUILDING_TILE_ADDRESS = buildingTiles,
          WALL_FAMILY = WALL_FAMILY_FLAGS,
          STOCKPILE = ROUTE.stockpileFlag,
          RETARGET_ENABLED_ADDRESS = control + C.RETARGET_ENABLED,
          LAST_REDIRECT_ADDRESS = control + C.LAST_REDIRECT,
          REDIRECT_ADDRESS = redirect or tunneler + TUNNELER_TAIL,
          REDIRECT_HOW_ADDRESS = control + C.REDIRECT_HOW,
          RECORD_ADDRESS = control + C.RECORD,
          ALG_RESULT_ADDRESS = algResult,
          DIAGNOSTICS_ADDRESS = control + C.DIAGNOSTICS,
          REPORT_ADDRESS = report,
          REPORT_PAD_ADDRESS = reportPad,
          DENIAL_ENABLED_ADDRESS = control + C.DENIAL_ENABLED,
          DURATION_ADDRESS = control + C.DENIAL_DURATION,
          TICKS_ADDRESS = ticks,
          LAST_TICK_ADDRESS = control + C.LAST_TICK,
          ZONES_ADDRESS = zones,
          ZONES_END_ADDRESS = zones + ZONE_COUNT * ZONE_SIZE,
          STACK_RADIUS = DENIAL_STACK_RADIUS,
          STACK_SPAN = 2 * DENIAL_STACK_RADIUS,
          TAIL_ADDRESS = tunneler + TUNNELER_TAIL,
          RETURN_ADDRESS = tunneler + TUNNELER_ARRIVED_HOOK + TUNNELER_ARRIVED_HOOK_SIZE,
        })
        writeJump(tunneler + TUNNELER_ARRIVED_HOOK, arrival, TUNNELER_ARRIVED_HOOK_SIZE)
        for _, patch in ipairs(denialPatches or {}) do pending[#pending + 1] = patch end
        if routePatches then
          for _, patch in ipairs(routePatches) do pending[#pending + 1] = patch end
          if not collapseReady then
            for _, patch in ipairs(collapsePatches) do pending[#pending + 1] = patch end
          end
        end
      end)
    end
    retargetReady = routingReady == true and routePatches ~= nil
    denialReady = routingReady == true and denialPatches ~= nil
    collapseReady = collapseReady or retargetReady
    if not retargetReady then writeInteger(control + C.RETARGET_ENABLED, 0) end
    if not denialReady then writeInteger(control + C.DENIAL_ENABLED, 0) end
    if not collapseReady then
      familyReady, targetReady = false, false
      writeInteger(control + C.FAMILY_READY, 0)
      writeInteger(control + C.OVERLAY_ON, 0)
    elseif overlayPatches then
      self.markReady = publish("The tunnel mark", overlayPatches)
      if not self.markReady then writeInteger(control + C.OVERLAY_ON, 0) end
    end

    if denialReady and messageOn then
      -- The refusal the player reads. The module's own line has to go into the game's text
      -- through textResourceModifier; if that module is not there, or says no, the message
      -- is left exactly as the game writes it.
      -- cr.tex and its encoding are available at the framework's afterInit.
      -- Do not install a message hook pointing at an absent/rejected string.
      local attempted = false
      hooks.registerHookCallback("afterInit", function()
        if attempted or self.control ~= control then return end
        attempted = true
        local ready = install("The tunnel breach message", function()
          local site = scanOptional(AOB_PLACEMENT_MESSAGE, "the placement refusal message")
          if not site or not guardsHold(site, MESSAGE_GUARDS, "the placement refusal message") then
            error("The placement check could not be verified.", 0)
          end
          local message = core.allocateAssembly(templates.placement_message, {
            MINE_ADDRESS = control + C.MINE,
            MINE_TICK_ADDRESS = control + C.MINE_TICK,
            TICKS_ADDRESS = ticks,
            MESSAGE_ENTRY = MESSAGE_ENTRY,
            RETURN_ADDRESS = site + MESSAGE_HOOK + MESSAGE_HOOK_SIZE,
          })
          writeJump(site + MESSAGE_HOOK, message, MESSAGE_HOOK_SIZE)
          local texts = modules and modules.textResourceModifier
          local language = texts and texts:GetLanguage()
          local text = type(language) == "string" and require("messages")[language:lower()]
          if not text or not texts:SetText(MESSAGE_GROUP, MESSAGE_ENTRY, text) then
            error("The localized text could not be installed.", 0)
          end
        end)
        if ready then log(INFO, "improved-tunnelers: localized placement refusal enabled.") end
      end)
    end
    ---------------------------------------------------------------------------------
    -- 2b. Towers and gates as tunnel targets
    ---------------------------------------------------------------------------------

    local targetsReady = retargetReady
    if not targetsReady and (targetsOn or underOn) then
      targetsReady = install("Expanded tunnel targets and routes", prepareTargets)
    end

    -- Nothing aims at a tunneler that is underground.
    local aimReady = false
    local aimSite = untargetableOn and scanOptional(AOB_WORTH_AIMING_AT, "the worth-aiming-at test") or nil
    if aimSite ~= nil and unitBase ~= nil
        and guardsHold(aimSite, AIM_GUARDS, "the worth-aiming-at test") then
      aimReady = install("Protection from attacks while digging", function()
        local hidden = core.allocateAssembly(templates.not_a_target, {
          ENABLED_ADDRESS = control + C.HIDE_TARGET,
          UNIT_TYPE = (unitBase + UNIT_TYPE) & 0xFFFFFFFF,
          UNIT_STATE = (unitBase + UNIT_STATE) & 0xFFFFFFFF,
          TUNNELER_TYPE = UNIT_TYPE_TUNNELER,
          RETURN_ADDRESS = aimSite + AIM_HOOK + AIM_HOOK_SIZE,
        })
        writeJump(aimSite + AIM_HOOK, hidden, AIM_HOOK_SIZE)
      end)
    elseif untargetableOn then
      log(ERROR, "Protection from attacks while digging is off. The attack check could not be bound.")
    end

    -- Killing pits let underground tunnellers pass.
    local trapReady = false
    local pitSite = trapProofOn and unitBase ~= nil
      and scanOptional(ROUTE.killingPit, "the killing pit's damage") or nil
    if pitSite ~= nil then
      trapReady = install("Protection from killing pits while digging", function()
        local pit = core.allocateAssembly(templates.trap_proof, {
          UNIT_TYPE = (unitBase + UNIT_TYPE) & 0xFFFFFFFF,
          UNIT_STATE = (unitBase + UNIT_STATE) & 0xFFFFFFFF,
          TUNNELER_TYPE = UNIT_TYPE_TUNNELER,
          RETURN_ADDRESS = pitSite + ROUTE.killingPitHook,
        })
        writeJump(pitSite, pit, ROUTE.killingPitHook)
      end)
    elseif trapProofOn then
      log(ERROR, "Protection from killing pits while digging is off. The trap check could not be bound.")
    end

    -- ... and the shooters' own enemy scan passes them by too (mangonels, idle archers).
    local scanSite = (aimReady and unitBase ~= nil)
      and scanOptional(ROUTE.enemyScan, "the shooters' enemy scan") or nil
    if scanSite ~= nil then
      local hook = scanSite + ROUTE.enemyScanHook
      local typeOffset = readInteger(hook + 4)
      install("Protection from shooters' scans while digging", function()
        local skip = core.allocateAssembly(templates.not_scanned, {
          ENABLED_ADDRESS = control + C.HIDE_TARGET,
          TYPE_OFFSET = typeOffset,
          STATE_OFFSET = (typeOffset - UNIT_TYPE + UNIT_STATE) & 0xFFFFFFFF,
          TUNNELER_TYPE = UNIT_TYPE_TUNNELER,
          NEXT_ADDRESS = jumpTarget(scanSite + ROUTE.enemyScanNext),
          RETURN_ADDRESS = hook + ROUTE.enemyScanHookSize,
        })
        writeJump(hook, skip, ROUTE.enemyScanHookSize)
      end)
    elseif aimReady then
      log(ERROR, "Protection from shooters' scans while digging is off. The shooters' enemy scan was not found.")
    end

    if setting(config, "digging", "need_target") then
      ROUTE.needReady = install("Digging in only with a target in reach", function()
        if not (tunneler and unitBase and guardsHold(tunneler, ROUTE.need.guards, "the dig-in")) then
          error("The dig-in could not be verified.", 0)
        end
        if not search then
          error("The tunnel target search could not be verified.", 0)
        end
        local function field(offset) return (unitBase + offset) & 0xFFFFFFFF end
        writeJump(tunneler + ROUTE.need.hook, core.allocateAssembly(templates.need_target, {
          UNIT_OWNER = field(UNIT_OWNER),
          UNIT_WORKPLACE = field(UNIT_WORKPLACE),
          UNIT_TILE = field(UNIT_TILE),
          UNIT_STATE = field(UNIT_STATE),
          UNIT_SIEGE_TARGET = field(UNIT_SIEGE_TARGET),
          UNIT_BUILD_JOB = field(0xA0),
          UNIT_FRAME = field(0x2B0),
          UNIT_MOVING = field(0x2BE),
          HUMANS_ADDRESS = readAddress(tunneler + ROUTE.need.humans + 3),
          BUILDING_STRIDE = SEARCH_STRIDE,
          BUILDING_X = (buildingBase + BUILDING_X) & 0xFFFFFFFF,
          BUILDING_Y = (buildingBase + BUILDING_Y) & 0xFFFFFFFF,
          NO_RUBBLE_ADDRESS = readAddress(tunneler + ROUTE.need.noRubble + 2),
          BUILDINGS_ADDRESS = readAddress(tunneler + ROUTE.need.buildings + 1),
          DESTROY_ADDRESS = callTarget(tunneler + ROUTE.need.destroy),
          DIG_RANGE = digRange,
          PATH_STATE_ADDRESS = readAddress(finder + FIND_PATH_STATE_OPERAND),
          SEARCH_ADDRESS = search,
          ALG_RESULT_ADDRESS = readAddress(finder + FIND_RESULT_OPERAND),
          CURRENT_UNIT_ADDRESS = currentUnit,
          DIAGNOSTICS_ADDRESS = control + C.DIAGNOSTICS,
          REPORT_ADDRESS = report,
          REPORT_PAD_ADDRESS = reportPad,
          TAIL_ADDRESS = tunneler + TUNNELER_TAIL,
          RETURN_ADDRESS = tunneler + ROUTE.need.hook + 7,
        }), 7)
      end)
      ROUTE.placeReady = install("Placing a dig site only with a target in reach", function()
        local site = ticks and search and scanOptional(ROUTE.placeCheck, "the build cursor's check")
        if not site then error("The build cursor's check could not be verified.", 0) end
        local map = readAddress(site + 12)
        local command = readAddress(site + 23)
        if command ~= map + 0x5548E4 then
          error("The build cursor's state is not where it was expected.", 0)
        end
        -- tile x, tile y, tick and answer of the last look, then the message to show: the
        -- game's own "too close to the enemy" until the module's line is in.
        ROUTE.placeSeen = core.allocate(20, true)
        writeInteger(ROUTE.placeSeen + 16, 0x11)
        writeJump(site + 21, core.allocateAssembly(templates.place_target, {
          COMMAND_ADDRESS = command,
          BLOCKED_ADDRESS = map + 0x554934,
          REASON_ADDRESS = map + 0x554938,
          PLACE_X_ADDRESS = map + 0x554928,
          PLACE_Y_ADDRESS = map + 0x55492C,
          LOCAL_PLAYER_ADDRESS = readAddress(site + 6),
          TICKS_ADDRESS = ticks,
          SEEN_ADDRESS = ROUTE.placeSeen,
          DIG_RANGE = digRange,
          PATH_STATE_ADDRESS = readAddress(finder + FIND_PATH_STATE_OPERAND),
          SEARCH_ADDRESS = search,
          ALG_RESULT_ADDRESS = readAddress(finder + FIND_RESULT_OPERAND),
          RETURN_ADDRESS = site + 27,
        }), 6)
      end)
      if ROUTE.placeReady then
        hooks.registerHookCallback("afterInit", function()
          if self.control ~= control then return end
          local ok, done = pcall(function()
            local texts = modules.textResourceModifier
            local text = require("messages").outOfReach[texts:GetLanguage():lower()]
            return text and texts:SetText(MESSAGE_GROUP, ROUTE.placeMessage, text)
          end)
          if ok and done then
            writeInteger(ROUTE.placeSeen + 16, ROUTE.placeMessage)
          else
            log(INFO, "improved-tunnelers: the out of reach message could not be installed.")
          end
        end)
      end
    end
    if retargetReady then
      install("Tunnels waiting for their target", function()
        local site = scanOptional(ROUTE.entrance, "the tunnel entrance's update")
        if not site or not guardsHold(site, {
          [ROUTE.entranceHook] = { 0x66, 0x89, 0xB8 },
          [ROUTE.entranceFrame] = { 0x66, 0x89, 0xB8 },
          [ROUTE.entranceOut] = { 0x5F, 0xC3 },
        }, "the tunnel entrance's update") then
          error("The tunnel entrance's update could not be verified.", 0)
        end
        writeJump(site + ROUTE.entranceHook, core.allocateAssembly(templates.await_target, {
          UNIT_MOVE_STATUS = (unitBase + 0xF6) & 0xFFFFFFFF,
          COUNTER_ADDRESS = readAddress(finder + ROUTE.findCounterOperand),
          PLAYING_ADDRESS = readAddress(site + ROUTE.entranceHook + 3),
          FRAME_ADDRESS = readAddress(site + ROUTE.entranceFrame + 3),
          OUT_ADDRESS = site + ROUTE.entranceOut,
          RETURN_ADDRESS = site + ROUTE.entranceHook + 7,
        }), 7)
      end)
    end

    if reachSite ~= nil then
      install("Tunnel reach", function()
        for offset, reach in pairs(ROUTE.reaches) do
          stage(reachSite + offset, { 0xB9, table.unpack(core.itob(math.min(reach, digRange))) })
        end
      end)
    end

    ---------------------------------------------------------------------------------
    -- 3. The attack-here button, and the dig tunnel button one slot along
    ---------------------------------------------------------------------------------

    local uiReady = false
    local render = uiOn and scanOptional(AOB_RENDER_UNIT_BUTTONS, "the unit command buttons") or nil
    local click = uiOn and scanOptional(AOB_UNIT_BUTTON_CLICK, "the unit command button clicks") or nil
    local toolbar = uiOn and scanOptional(AOB_TOOLBAR_CLICK, "the toolbar button handler") or nil
    if toolbar ~= nil then toolbar = toolbar + TOOLBAR_START end
    local toolbarChain, toolbarChainReturn
    if toolbar ~= nil then toolbarChain, toolbarChainReturn = redirectedTo(toolbar) end
    if render ~= nil and click ~= nil and toolbar ~= nil
        and guardsHold(render, RENDER_GUARDS, "the unit command buttons")
        and guardsHold(click, { [CLICK_TUNNELER_BRANCH] = CLICK_GUARD },
          "the unit command button clicks")
        and (toolbarChain or guardsHold(toolbar, { [0] = TOOLBAR_GUARD }, "the toolbar button handler")) then

      uiReady = install("The tunneler command buttons", function()
        -- The attack-here slot: step over the branch that turns it into the dig tunnel
        -- button, so tunnelers fall through to the sword every other soldier gets. Two
        -- bytes, je -> jmp.
        stage(render + RENDER_TUNNELER_BRANCH, { 0xEB })

        -- ... and the same branch in the click handler, so the button does what it shows.
        stage(click + CLICK_TUNNELER_BRANCH, { 0xEB })

        -- The slot to the right of it draws the dig tunnel button now.
        local slot = core.allocateAssembly(templates.render_tunnel_button, {
          ENABLED_ADDRESS = control + C.UI_ENABLED,
          ENGINEER_SELECTED_ADDRESS = readAddress(render + RENDER_ENGINEER_OPERAND),
          UNITS_STATE_ADDRESS = readAddress(render + RENDER_UNITS_STATE_OPERAND),
          TUNNELERS_ONLY_ADDRESS = callTarget(render + RENDER_TUNNELERS_ONLY_CALL),
          GAME_MODE_ADDRESS = readAddress(render + RENDER_GAME_MODE_OPERAND),
          BUTTON_PICTURE_ADDRESS = readAddress(render + RENDER_PICTURE_OPERAND),
          HELP_TEXT_ADDRESS = readAddress(render + RENDER_HELP_TEXT_OPERAND),
          BUTTON_INACTIVE_ADDRESS = readAddress(render + RENDER_INACTIVE_OPERAND),
          RENDER_BUTTON_ADDRESS = callTarget(render + RENDER_BUTTON_CALL),
          TUNNEL_PICTURE = TUNNEL_PICTURE,
          TUNNEL_HELP_TEXT = TUNNEL_HELP_TEXT,
          RENDER_RETURN_ADDRESS = render + RENDER_RETURN,
          RETURN_ADDRESS = render + RENDER_BUILD_SLOT_HOOK + RENDER_BUILD_SLOT_HOOK_SIZE,
        })
        writeJump(render + RENDER_BUILD_SLOT_HOOK, slot, RENDER_BUILD_SLOT_HOOK_SIZE)

        -- ... and sends the tunnel command when it is clicked.
        local press = core.allocateAssembly(templates.tunnel_button_click, {
          ENABLED_ADDRESS = control + C.UI_ENABLED,
          UNITS_STATE_ADDRESS = readAddress(render + RENDER_UNITS_STATE_OPERAND),
          TUNNELERS_ONLY_ADDRESS = callTarget(render + RENDER_TUNNELERS_ONLY_CALL),
          ENGINEER_BUILD_COMMAND = ENGINEER_BUILD_COMMAND,
          TUNNEL_COMMAND = TUNNEL_COMMAND,
          SYNC_STATUS_ADDRESS = toolbarChain and 0 or readAddress(toolbar + TOOLBAR_SYNC_OPERAND),
          RETURN_ADDRESS = toolbar + TOOLBAR_HOOK_SIZE,
          CHAIN_ADDRESS = toolbarChain or 0,
          CHAIN_RETURN_ADDRESS = toolbarChainReturn or 0,
        })
        writeJump(toolbar, press, TOOLBAR_HOOK_SIZE)
      end)
    elseif uiOn then
      log(ERROR, "The tunneler command buttons are off. The game controls could not be bound.")
    end

    ---------------------------------------------------------------------------------
    -- 4. Stances
    ---------------------------------------------------------------------------------

    local stanceReady = false
    if tunneler ~= nil and (stancesOn or unselectableOn) then
      stanceReady = install("Tunneler stance and selection changes", function()
        local stance = core.allocateAssembly(templates.stance, {
          ENABLED_ADDRESS = control + C.STANCE_ENABLED,
          CURRENT_UNIT_ADDRESS = currentUnit,
          UNIT_STATE = (unitBase + UNIT_STATE) & 0xFFFFFFFF,
          UNIT_LOOKING_AROUND = (unitBase + UNIT_LOOKING_AROUND) & 0xFFFFFFFF,
          UNIT_SELECTABLE = (unitBase + UNIT_SELECTABLE) & 0xFFFFFFFF,
          HIDE_ENABLED_ADDRESS = control + C.HIDE_SELECT,
          RETURN_ADDRESS = tunneler + 7,
        })
        writeJump(tunneler, stance, 7)
      end)
    elseif stancesOn or unselectableOn then
      log(ERROR, "Tunneler stance and selection changes are off. The tunneler update could not be bound.")
    end



    ---------------------------------------------------------------------------------
    -- 5. Tunnellers in AI raids
    ---------------------------------------------------------------------------------

    local raidsReady = false
    local tribeSite = raidsOn and scanOptional(ROUTE.raids.tribeAob, "the AI's raid troop lookup") or nil
    local guildSite = raidsOn and scanOptional(ROUTE.raids.guildAob, "the AI's recruiting building test") or nil
    if tribeSite ~= nil and guildSite ~= nil
        and guardsHold(guildSite, ROUTE.raids.guildGuards, "the AI's recruiting loop")
        and guardsHold(tribeSite, ROUTE.raids.tribeGuards, "the AI's raid troop lookup") then
      raidsReady = install("Tunnelers in AI raids", function()
        local hook = tribeSite + ROUTE.raids.tribeHook
        local tribe = core.allocateAssembly(templates.raid_tribe, {
          UNIT_TYPE_OPERAND = readInteger(hook + 3),
          CHANGE_INTO_OPERAND = readInteger(tribeSite + ROUTE.raids.changeInto + 3),
          ENABLED_ADDRESS = control + C.RAIDS_ENABLED,
          TUNNELER_TYPE = UNIT_TYPE_TUNNELER,
          STAND_IN_TYPE = ROUTE.raids.role(UNIT_TYPE_TUNNELER),
          RETURN_ADDRESS = hook + 7,
          DIAGNOSTICS_ADDRESS = control + C.DIAGNOSTICS,
          REPORT_ADDRESS = report,
          REPORT_PAD_ADDRESS = reportPad,
          UNIT_SIZE = UNIT_SIZE,
        })
        local guild = core.allocateAssembly(templates.raid_no_guild, {
          ENABLED_ADDRESS = control + C.RAIDS_ENABLED,
          TUNNELER_TYPE = UNIT_TYPE_TUNNELER,
          RECRUIT_ADDRESS = guildSite + 8,
          EXIT_ADDRESS = jumpTarget(guildSite + 2),
          NEXT_ADDRESS = guildSite + ROUTE.raids.guildNext,
          DIAGNOSTICS_ADDRESS = control + C.DIAGNOSTICS,
          REPORT_ADDRESS = report,
          REPORT_PAD_ADDRESS = reportPad,
        })
        writeJump(hook, tribe, 7)
        writeJump(guildSite, guild, 8)
      end)
    elseif raidsOn then
      log(ERROR, "Tunnelers in AI raids are off. AI recruitment could not be bound.")
    end
    self.raidsOn = raidsReady and raidsOn


    if diagnosticsOn and tunneler ~= nil and unitBase ~= nil then
      install("Tunneler update diagnostics", function()
        -- The stopwatch round every tunneller update, for the diagnostics.
        -- It calls whatever sits on the entry already - the stance hook, when that is on -
        -- or else the two instructions it replaces, so it is always the outermost.
        local body
        if (readByte(tunneler) & 0xFF) == 0xE9 then
          body = (tunneler + 5 + readInteger(tunneler + 1)) & 0xFFFFFFFF
        else
          body = core.allocateAssembly(templates.tunneler_entry, {
            FIRST_OPERAND = readAddress(tunneler + 3),
            RETURN_ADDRESS = tunneler + 7,
          })
        end
        -- ... and the watch on every tunneller that has dug in. The owner's AI attack state is
        -- read through UpdateTunneler's own `add [edi + player data + army size], edx`.
        local watch = core.allocateCode({ 0xC3 })
        if guardsHold(tunneler, ROUTE.watch.guards, "the tunneller's player data") then
          local playerData = (readAddress(tunneler + ROUTE.watch.armyOperand)
            - ROUTE.watch.armySize) & 0xFFFFFFFF
          local unitAt = function(offset) return (unitBase + offset) & 0xFFFFFFFF end
          watch = core.allocateAssembly(templates.tunnel_watch, {
            CURRENT_UNIT_ADDRESS = currentUnit,
            WATCH_UNITS = ROUTE.watch.units,
            WATCH_ADDRESS = core.allocate(ROUTE.watch.units * 2, true),
            UNIT_STATE = unitAt(UNIT_STATE),
            UNIT_UID = unitAt(UNIT_UID),
            UNIT_DYING = unitAt(UNIT_DYING),
            UNIT_LOGICAL = unitAt(UNIT_LOGICAL_STATE),
            UNIT_MOVE_STATUS = unitAt(UNIT_MOVE_STATUS),
            UNIT_PATH_INDEX = unitAt(UNIT_PATH_INDEX),
            UNIT_PATH_LENGTH = unitAt(UNIT_PATH_LENGTH),
            UNIT_WORKPLACE = unitAt(UNIT_WORKPLACE),
            UNIT_TILE = unitAt(UNIT_TILE),
            UNIT_OWNER = unitAt(UNIT_OWNER),
            BUILDING_STRIDE = SEARCH_STRIDE,
            BUILDING_LOGICAL = (buildingBase + ROUTE.watch.buildingLogical) & 0xFFFFFFFF,
            BUILDING_TYPE = (buildingBase + BUILDING_TYPE) & 0xFFFFFFFF,
            BUILDING_UNIT = (buildingBase + ROUTE.watch.buildingUnit) & 0xFFFFFFFF,
            PLAYER_STRIDE = ROUTE.watch.playerStride,
            AI_STATE_ADDRESS = playerData + ROUTE.watch.aiState,
            REPORT_ADDRESS = report,
            REPORT_PAD_ADDRESS = reportPad,
          })
        end
        local timed = core.allocateAssembly(templates.tunneler_timed, {
          WATCH_ADDRESS = watch,
          DIAGNOSTICS_ADDRESS = control + C.DIAGNOSTICS,
          CURRENT_UNIT_ADDRESS = currentUnit,
          UNIT_STATE = (unitBase + UNIT_STATE) & 0xFFFFFFFF,
          REDIRECT_HOW_ADDRESS = control + C.REDIRECT_HOW,
          SW_TUNNEL_ADDRESS = control + C.SW_TUNNEL,
          SW_COUNT_ADDRESS = control + C.SW_COUNT,
          SW_MAX_ADDRESS = control + C.SW_MAX,
          SW_MAX_STATE_ADDRESS = control + C.SW_MAX_STATE,
          SW_MAX_UNIT_ADDRESS = control + C.SW_MAX_UNIT,
          SW_MAX_HOW_ADDRESS = control + C.SW_MAX_HOW,
          BODY_ADDRESS = body,
        })
        writeJump(tunneler, timed, 7)
      end)
    end

    ---------------------------------------------------------------------------------

    -- Denial zones, lines and the collapse queue are the state a save carries.
    local capabilities
    if denialReady or retargetReady or collapseReady then
      capabilities = table.concat({
        tostring(denialReady), tostring(retargetReady), tostring(targetsReady),
        tostring(collapseReady), tostring(terrainOn and collapseReady), tostring(familyReady), tostring(aimReady),
        tostring(stanceReady), tostring(raidsReady), tostring(anchor ~= nil),
        tostring(campIds ~= nil),
      }, '/')
    end
    local attached, reason = pcall(state.attach, self, C, layout, capabilities)
    if not attached then
      self:disable()
      log(ERROR, "Improved Tunnelers save support is off. " .. tostring(reason))
      return
    end

    log(INFO, string.format(
      "improved-tunnelers: tunnels reach %d tiles, build denial %s%s, tunnels %s, targets %s, collapse %s, "
      .. "buttons %s, tunnelers %s, stances %s, AI raid tunnellers %s.",
      digRange, denialOn and (denialReady and string.format("on, %d ticks", denialTicks) or "unavailable")
        or "off",
      (denialReady and messageOn)
        and ", localized refusal pending game-text initialization"
        or "",
      retargetOn and (retargetReady and string.format(
        "gather on lines and are sent on %s up to %d times, reaching %d tiles",
        (anchor ~= nil) and ((campIds ~= nil) and "towards the enemy campfire"
          or "towards the enemy keep") or "to the nearest fortification",
        retargetMax, retargetRange)
        .. (joinDistance > 0 and string.format(", joining lines begun within %d tiles", joinDistance) or "")
        or "unavailable") or "as the game digs them",
      targetsReady and (targetsOn and "walls, towers and gates" or "walls only")
        .. (underOn and ", digging under the town" or "")
        .. (familyReady and ", stairs and crenellations damaged as wall is" or "")
        or ((targetsOn or underOn) and "unavailable" or "walls only"),
      collapseReady and (targetReady and string.format("%d damage", collapseDamage)
        or "the game's demolition") .. (spreadOn and string.format(" and %d within %d tiles",
        spreadDamage, spreadRadius) or "") .. string.format(", falling in at %d tiles a second", collapseSpeed)
        .. (entranceLostOn and ", a lost entrance strikes where its tunnel had got to" or "")
        .. (ROUTE.needReady and ", digging in only with a target in reach" or "")
        .. (ROUTE.placeReady and ", placing checked too" or "")
        .. (ROUTE.spareOn and ", friendly buildings and entrances spared" or "")
        or (queueWanted and "unavailable" or "as the game does it"),
      uiOn and (uiReady and "on" or "unavailable") or "off",
      ((aimReady and untargetableOn) and "hidden while digging" or "as the game leaves them")
        .. (trapReady and ", safe from killing pits underground" or "")
        .. (self.markReady and ", marked in red where they run under raised ground" or ""),
      stancesOn and (stanceReady and "on" or "unavailable") or "off",
      raidsOn and (raidsReady and "on" or "unavailable") or "off"))
    if diagnosticsOn then
      log(INFO, "improved-tunnelers: diagnostics are on; every tunnel dug in, every arrival "
        .. "and every building attempt near a denial writes a line to this log.")
    end
  end,

  ---Read-only: the unit type an AI raid takes unitType for, or nil for the game's own.
  raidRoleFor = function(self, unitType)
    return self.raidsOn and ROUTE.raids.role(unitType) or nil
  end,

  ---Put the game's own bytes back and switch every hook that stays behind inert.
  disable = function(self, config)
    if self.control ~= nil then
      writeInteger(self.control + C.DENIAL_ENABLED, 0)
      writeInteger(self.control + C.RETARGET_ENABLED, 0)
      writeInteger(self.control + C.TARGETS_ENABLED, 0)
      writeInteger(self.control + C.UI_ENABLED, 0)
      writeInteger(self.control + C.STANCE_ENABLED, 0)
      writeInteger(self.control + C.OVERLAY_ON, 0)
    end
    self.markReady = nil
    self.raidsOn = nil
    -- Newest first: two hooks on one address (the stopwatch over the stance) come off in
    -- the order they went on, and the game's own bytes are the last thing written back.
    local patched = self.patched or {}
    for index = #patched, 1, -1 do
      core.writeCodeBytes(patched[index].address, patched[index].bytes)
    end
    self.patched = {}
    self.control = nil
  end,

}
