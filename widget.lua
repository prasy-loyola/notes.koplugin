--[[
-- This is the notes widget which is going to do the drawing
--]]

local logger = require("logger")
local Blitbuffer = require("ffi/blitbuffer")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")
local Screen = require("device").screen
local InputListener = require("./inputlistener")
local RenderImage = require("ui/renderimage")
local _ = require("gettext")
local ffiutil = require("ffi/util")
local T = ffiutil.template
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")

-- Unsaved changes of the pages left behind: only the current page stays in memory
local SPILL_DIR = DataStorage:getDataDir() .. "/cache/notes"

---@class BlitBuffer
---@field paintRect fun(x: integer, y: integer, w: integer, h:integer, value: any, setter: any)
---@field paintRectRGB32 fun(x: integer, y: integer, w: integer, h:integer, value: any, setter: any)
---@field free fun()

local PEN_COLOR = Blitbuffer.colorFromName("red")
local BLACK_INK = Blitbuffer.colorFromString("#000000")
local WHITE = Blitbuffer.colorFromString("#ffffff")
local TRANSPARENT_ALPHA = Blitbuffer.colorFromString("#00000000")
local PEN_BRUSH_SIZE = 3
local ERASER_BRUSH_SIZE = PEN_BRUSH_SIZE * 3
-- How far outside the canvas, in pixels, a stroke still follows its edge: the margin and the border of the frame
local EDGE = 13
-- Undo: before a stroke first paints over a tile of the page, the tile is kept; a clear keeps the whole page.
-- The history is bounded in bytes, its oldest steps dropped first: a clear keeps about 5.6 MB on a 1072x1448 screen.
local UNDO_TILE = 64
local UNDO_MAX_BYTES = 24 * 1024 * 1024

---@class Dimension
---@field x int
---@field y int
---@field w int
---@field h int
---@field offsetBy  fun(x, y)

---@class Page
---@field _bb BlitBuffer|nil only the current page is in memory
---@field file string|nil its PNG in the notes folder, as last loaded or saved
---@field spill string|nil a PNG of its unsaved changes, written when the page was left
---@field modified boolean changed since it was loaded or saved
---@field templatePath string
---@field templateEnabled boolean
---

---@class NotesWidget
---@field dimen Dimension
---@field lastEvents table<integer, TouchEvent> last touch event of each slot
---@field brushSize integer
---@field penColor integer
---@field backgroundColor integer
---@field isRunning boolean
---@field pages Page[]
---@field currentPage integer
---@field saveToDir func(path)
---@field loadNotes func(path)
---@field setDirty fun()
---@field toggleTemplate fun()
---@field removeTemplate fun()
---@field fingerInputEnabled boolean
---@field eraserEnabled boolean
---@field toggleEraserEnabled fun()

---@type map<string,BlitBuffer>
local TEMPLATES = {
}

---@type NotesWidget
local NotesWidget = Widget:extend {
}

local BLANK_TEMPLATE_PATH = "::BLANK::";

---@param templatePath string
---@param templateEnabled boolean
---@return BlitBuffer
function NotesWidget:get_template_bb(templatePath, templateEnabled)
  if not (templatePath and templateEnabled) then
    templatePath = BLANK_TEMPLATE_PATH
  end

  if not TEMPLATES[templatePath] then
    local bb

    if BLANK_TEMPLATE_PATH == templatePath then
      bb = Blitbuffer.new(self.dimen.w, self.dimen.h, Blitbuffer.TYPE_BBRGB32);
      bb:paintRectRGB32(0, 0, self.dimen.w, self.dimen.h, self.backgroundColor);
    else
      bb = RenderImage:renderImageFile(templatePath, false, self.dimen.w, self.dimen.h);
    end

    TEMPLATES[templatePath] = bb
  end
  return TEMPLATES[templatePath]
end

function NotesWidget:init()
  logger.info("NotesWidget:init()")
  -- Until the plugin sizes the canvas to the space left under its title bar and buttons, setCanvasSize
  self.dimen = Geom:new {
    w = math.floor(Screen:getSize().w * 0.95),
    h = math.floor(Screen:getSize().h * 0.95),
  };
  -- Spilled pages of an earlier run: their notes are gone with it
  if lfs.attributes(SPILL_DIR, "mode") == "directory" then
    for f in lfs.dir(SPILL_DIR) do
      if f:match("^page%-%d+%.png$") then os.remove(SPILL_DIR .. "/" .. f) end
    end
  end
  self.lastEvents = {}
  self.brushSize = 3
  self.backgroundColor = WHITE
  self.penColor = PEN_COLOR
  self.pages = {}
  self.history = {}
  self.historyBytes = 0
  self.eraserEnabled = false
  self:newPage()
end

function NotesWidget:getSize()
  return self.dimen;
end

---Sizes the canvas, in whole pixels, and logs it. Pages in memory are unloaded, their changes spilled, and read again
---when shown, never stretched: a smaller page padded, a larger one kept whole and shown cropped.
---@param w integer
---@param h integer
function NotesWidget:setCanvasSize(w, h)
  w, h = math.floor(w), math.floor(h)
  if w == self.dimen.w and h == self.dimen.h then
    return
  end
  logger.info("NW: canvas", w, "x", h)
  -- Undo steps hold places on the canvas
  self:forgetUndo()
  for i in ipairs(self.pages) do
    self:unloadPage(i)
  end
  for path, bb in pairs(TEMPLATES) do
    bb:free()
    TEMPLATES[path] = nil
  end
  self.dimen.w, self.dimen.h = w, h
  self:setDirty()
end

function NotesWidget:paintTo(bb, x, y)
  self.dimen.x = x;
  self.dimen.y = y;
  if not self.dimen or self.dimen.x == 0 or self.dimen.y == 0 then
    return
  end
  if #self.pages == 0 then
    self:newPage();
  end
  logger.dbg("NotesWidget:paintTo", x, y);
  local page = self.pages[self.currentPage];

  if page.templatePath then
    bb:blitFrom(self:get_template_bb(page.templatePath, page.templateEnabled), x, y, 0, 0, self.dimen.w, self.dimen.h)
  end
  bb:alphablitFrom(self:loadPage(self.currentPage), x, y, 0, 0, self.dimen.w, self.dimen.h)
  logger.dbg("NotesWidget:paintTo dimen: ", self.dimen);
end

---comment
---@param p1 TouchEvent
---@param p2 TouchEvent
function NotesWidget:interPolate(p1, p2)
  if not p1 or not p2 then
    return
  end

  local bb = self:loadPage(self.currentPage)

  self:keepForUndo(math.min(p1.x, p2.x), math.min(p1.y, p2.y), math.max(p1.x, p2.x), math.max(p1.y, p2.y))
  bb:paintRectRGB32(p1.x, p1.y, self.brushSize, self.brushSize, self.penColor);
  bb:paintRectRGB32(p2.x, p2.y, self.brushSize, self.brushSize, self.penColor);
  if p1.x == p2.x and p1.y == p2.y then
    return
  end
  local x0 = p1.x < p2.x and p1.x or p2.x
  local x1 = p1.x > p2.x and p1.x or p2.x
  local y0 = p1.x < p2.x and p1.y or p2.y
  local y1 = p1.x > p2.x and p1.y or p2.y

  local xDiff = x1 - x0

  for x = x0 + 1, x1, 1 do
    local y = math.floor(((y0 * (x1 - x)) + (y1 * (x - x0))) / xDiff)
    if x == 0 or y == 0 then return end
    bb:paintRectRGB32(x, y, self.brushSize, self.brushSize, self.penColor);
  end

  x0 = p1.y < p2.y and p1.x or p2.x
  x1 = p1.y > p2.y and p1.x or p2.x
  y0 = p1.y < p2.y and p1.y or p2.y
  y1 = p1.y > p2.y and p1.y or p2.y

  local yDiff = y1 - y0
  for y = y0 + 1, y1, 1 do
    local x = math.floor(((x0 * (y1 - y)) + (x1 * (y - y0))) / yDiff)
    if x == 0 or y == 0 then return end
    bb:paintRectRGB32(x, y, self.brushSize, self.brushSize, self.penColor);
  end
end


---@param enabled boolean
function NotesWidget:toggleEraserEnabled(enabled)
  self.eraserEnabled = not self.eraserEnabled
end

---@param tEvent TouchEvent
---@param hook_params any
function NotesWidget:touchEventListener(tEvent, hook_params)
  if not self.isRunning or not tEvent then
    return
  end

  if tEvent.toolType == InputListener.ToolType.FINGER then
    if (not self.fingerInputEnabled) then
      return
    end
    if self.useFingerAsEraser then
      tEvent.type = InputListener.TouchEventType.ERASER_DOWN 
      logger.dbg("NW: Using finger as eraser for event:", tEvent)
    end
  end

  local penWidth = self.penWidth or PEN_BRUSH_SIZE
  self.penColor = self.blackInk and BLACK_INK or PEN_COLOR
  self.brushSize = penWidth
  if self.eraserEnabled or tEvent.type == InputListener.TouchEventType.ERASER_DOWN then
    self.penColor = TRANSPARENT_ALPHA
    self.brushSize = penWidth * ERASER_BRUSH_SIZE / PEN_BRUSH_SIZE
  end

  local tx = tEvent.x - self.dimen.x;
  local ty = tEvent.y - self.dimen.y;
  --- Boundary check
  if tx < 0 or tx > self.dimen.w or ty < 0 or ty > self.dimen.h then
    if not self.lastEvents[tEvent.slot] then
      return;
    end
    if tx < -EDGE or tx > self.dimen.w + EDGE or ty < -EDGE or ty > self.dimen.h + EDGE then
      self:leave(tEvent.slot)
      return;
    end
    -- A finger following an edge wavers in and out of the canvas: just outside, it is still on the edge
    tx = math.max(1, math.min(self.dimen.w - self.brushSize, tx))
    ty = math.max(1, math.min(self.dimen.h - self.brushSize, ty))
  end

  tEvent.x = tx
  tEvent.y = ty

  -- Only the previous event of the slot is needed, to join it to this one
  local prevTEvent = self.lastEvents[tEvent.slot]
  self.lastEvents[tEvent.slot] = tEvent
  local minX, minY, maxX, maxY = tEvent.x, tEvent.y, tEvent.x, tEvent.y

  local bb = self:loadPage(self.currentPage);
  self.pages[self.currentPage].modified = true
  if not (prevTEvent and tEvent.id == prevTEvent.id and tEvent.toolType == prevTEvent.toolType) then
    -- A new stroke: a new step of the undo history
    self:finishStroke()
  end
  if not self.stroke then
    self.stroke = { page = self.currentPage, tiles = {}, bytes = 0 }
  end
  if not prevTEvent or prevTEvent.left then
    self:keepForUndo(tEvent.x, tEvent.y, tEvent.x, tEvent.y)
    bb:paintRectRGB32(tEvent.x, tEvent.y, self.brushSize, self.brushSize, self.penColor);
  else
    -- Same contact, same tool: the same stroke, joined whatever the time between the two events
    if tEvent.id == prevTEvent.id and tEvent.toolType == prevTEvent.toolType then
      minX, minY = math.min(tEvent.x, prevTEvent.x), math.min(tEvent.y, prevTEvent.y)
      maxX, maxY = math.max(tEvent.x, prevTEvent.x), math.max(tEvent.y, prevTEvent.y)
      self:interPolate(prevTEvent, tEvent);
    else
      self:keepForUndo(tEvent.x, tEvent.y, tEvent.x, tEvent.y)
      bb:paintRectRGB32(tEvent.x, tEvent.y, self.brushSize, self.brushSize, self.penColor);
    end
  end

  --- @type Dimension
  local affectedArea = Geom:new({
    x = minX,
    y = minY,
    w = maxX - minX,
    h = maxY - minY,
  })
  --- @type Dimension
  local screenCoords = affectedArea:offsetBy(self.dimen.x, self.dimen.y)
  screenCoords.x = screenCoords.x - self.brushSize
  screenCoords.y = screenCoords.y - self.brushSize

  if screenCoords.x < 0 then screenCoords.x = 0 end
  if screenCoords.y < 0 then screenCoords.y = 0 end
  screenCoords.w = screenCoords.w + (self.brushSize * 2)
  screenCoords.h = screenCoords.h + (self.brushSize * 2)

  if self.fastRefresh then
    -- A quick low quality refresh while drawing, the whole stroke refreshed again when it ends
    self.strokeArea = self.strokeArea and self.strokeArea:combine(screenCoords) or screenCoords
    UIManager:setDirty(self, function()
      return "fast", screenCoords
    end)
  else
    self:setDirty(screenCoords)
  end
end

---The contact of a slot is away from the canvas, outside it or under another window: when it comes back, it draws from
---there, not in a line from where it left
---@param slot integer
function NotesWidget:leave(slot)
  if self.lastEvents[slot] then
    self.lastEvents[slot].left = true
  end
end

---The contact of a slot was lifted: its next event starts a new stroke
---@param slot integer
function NotesWidget:endStroke(slot)
  if self.lastEvents[slot] then
    self.lastEvents[slot] = nil
    if not next(self.lastEvents) then
      self:finishStroke()
      if self.strokeArea then
        self:setDirty(self.strokeArea)
        self.strokeArea = nil
      end
    end
    self:changed()
  end
end

---Keeps for undo the tiles of the current page under a rectangle about to be painted, the brush included,
---once per stroke
function NotesWidget:keepForUndo(x0, y0, x1, y1)
  local stroke = self.stroke
  if not stroke then
    return
  end
  local bb = self:loadPage(self.currentPage)
  local w, h = bb:getWidth(), bb:getHeight()
  local tx0, ty0 = math.max(0, math.floor(x0 / UNDO_TILE)), math.max(0, math.floor(y0 / UNDO_TILE))
  local tx1 = math.floor(math.min(w - 1, x1 + self.brushSize) / UNDO_TILE)
  local ty1 = math.floor(math.min(h - 1, y1 + self.brushSize) / UNDO_TILE)
  for ty = ty0, ty1 do
    for tx = tx0, tx1 do
      local key = ty * 65536 + tx
      if not stroke.tiles[key] then
        local x, y = tx * UNDO_TILE, ty * UNDO_TILE
        local tw, th = math.min(UNDO_TILE, w - x), math.min(UNDO_TILE, h - y)
        local tile = Blitbuffer.new(tw, th, bb:getType())
        tile:blitFrom(bb, 0, 0, x, y, tw, th)
        stroke.tiles[key] = { x = x, y = y, bb = tile }
        stroke.bytes = stroke.bytes + tonumber(tile.stride) * th
      end
    end
  end
end

---The stroke being drawn becomes a step of the undo history
function NotesWidget:finishStroke()
  local stroke = self.stroke
  self.stroke = nil
  if stroke and next(stroke.tiles) then
    self:pushUndo(stroke)
  end
end

---@param step table { page = index, tiles = { { x, y, bb } }, bytes = size }
function NotesWidget:pushUndo(step)
  table.insert(self.history, step)
  self.historyBytes = self.historyBytes + step.bytes
  while self.historyBytes > UNDO_MAX_BYTES and #self.history > 1 do
    self:dropUndo(table.remove(self.history, 1))
  end
end

function NotesWidget:dropUndo(step)
  for _, tile in pairs(step.tiles) do
    tile.bb:free()
  end
  self.historyBytes = self.historyBytes - step.bytes
end

---Undoes the last stroke, eraser stroke or clear of the current page
---@return boolean something was undone
function NotesWidget:undo()
  self:finishStroke()
  for i = #self.history, 1, -1 do
    local step = self.history[i]
    if step.page == self.currentPage then
      table.remove(self.history, i)
      local bb = self:loadPage(self.currentPage)
      for _, tile in pairs(step.tiles) do
        bb:blitFrom(tile.bb, tile.x, tile.y, 0, 0, tile.bb:getWidth(), tile.bb:getHeight())
      end
      self:dropUndo(step)
      self.lastEvents = {}
      self.pages[self.currentPage].modified = true
      self:changed()
      self:setDirty()
      return true
    end
  end
  return false
end

---Drops the whole undo history
function NotesWidget:forgetUndo()
  self.stroke = nil
  for _, step in ipairs(self.history or {}) do
    self:dropUndo(step)
  end
  self.history = {}
  self.historyBytes = 0
end

---Tell the plugin the notes changed, for its auto-save
function NotesWidget:changed()
  if self.onModified then
    self.onModified()
  end
end

---@return boolean any page changed since it was loaded or saved
function NotesWidget:isModified()
  for _, page in ipairs(self.pages) do
    if page.modified or page.spill then
      return true
    end
  end
  return false
end

---@param template_path string
function NotesWidget:setTemplate(template_path)
  self.pages[self.currentPage].templatePath = template_path;
  self.pages[self.currentPage].templateEnabled = true;
  self.pages[self.currentPage].modified = true
  self:changed()
  self:setDirty()
end

function NotesWidget:removeTemplate()
  self.pages[self.currentPage].templatePath = nil;
  self.pages[self.currentPage].modified = true
  self:changed()
  self:setDirty()
end

function NotesWidget:toggleTemplate()
  self.pages[self.currentPage].templateEnabled = not self.pages[self.currentPage].templateEnabled
  self.pages[self.currentPage].modified = true
  self:changed()
  self:setDirty()
end

-- A PNG file ends with its IEND chunk: a file cut short by a full disk or a write error lacks it
local PNG_SIGNATURE = "\137PNG\r\n\26\n"
local PNG_END = "\0\0\0\0IEND\174\66\96\130"

---@param path string
---@return boolean the file is a whole PNG
local function isWholePNG(path)
  local f = io.open(path, "rb")
  if not f then
    return false
  end
  local head = f:read(8)
  local size = f:seek("end")
  local tail
  if size and size >= 20 then
    f:seek("set", size - 12)
    tail = f:read(12)
  end
  f:close()
  return head == PNG_SIGNATURE and tail == PNG_END
end

---@param from string
---@param to string
---@return boolean copied
local function copyFile(from, to)
  local input = io.open(from, "rb")
  if not input then
    return false
  end
  local data = input:read("*a")
  input:close()
  local output = io.open(to, "wb")
  if not output then
    return false
  end
  local ok = output:write(data)
  output:close()
  return ok ~= nil
end

---Writes a PNG through a temporary file next to it: written by write(tmp), checked whole, synced to the disk, then
---renamed over path. On any failure, path is left as it was, the temporary file removed, and the error logged.
---@param path string
---@param write fun(tmp: string)
---@return boolean written
local function writeAtomically(path, write)
  local tmp = path .. ".tmp"
  os.remove(tmp)
  local ok, err = pcall(write, tmp)
  if ok and not isWholePNG(tmp) then
    ok, err = false, "incomplete file"
  end
  if ok then
    local f = io.open(tmp, "rb")
    ok, err = false, "cannot open the written file"
    if f then
      ok, err = ffiutil.fsyncOpenedFile(f)
      f:close()
    end
  end
  if ok then
    ok, err = os.rename(tmp, path)
  end
  if not ok then
    os.remove(tmp)
    logger.err("NW: could not write", path, err)
    return false
  end
  ffiutil.fsyncDirectory(path)
  return true
end

---Blank page, transparent over its template, at the canvas size or at the given one
---@param w integer|nil
---@param h integer|nil
---@return BlitBuffer
function NotesWidget:blankBB(w, h)
  w, h = w or self.dimen.w, h or self.dimen.h
  local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32);
  bb:paintRectRGB32(0, 0, w, h, TRANSPARENT_ALPHA);
  return bb
end

---The page in memory: from its spilled changes, else from its file, else blank
---@param i integer
---@return BlitBuffer
function NotesWidget:loadPage(i)
  local page = self.pages[i]
  if page._bb then
    return page._bb
  end
  local bb = page.spill and RenderImage:renderImageFile(page.spill, false)
  if not bb and page.file then
    bb = RenderImage:renderImageFile(page.file, false)
    if not bb then
      -- Shown blank, its file left alone: once drawn on, the page goes to the next free number
      logger.err("NW: could not read", page.file)
      page.file = nil
    end
  end
  if bb and (bb:getType() ~= Blitbuffer.TYPE_BBRGB32
      or bb:getWidth() < self.dimen.w or bb:getHeight() < self.dimen.h) then
    -- Always an RGB32 page: an emptied page is saved as a grey PNG and read back as a grey buffer, where the
    -- transparent paint of the eraser and of a clear comes out opaque black.
    -- Saved at another canvas size: kept as drawn, never stretched. Padded to the canvas where smaller; where larger,
    -- kept whole, shown cropped, and saved back whole.
    local fitted = self:blankBB(math.max(bb:getWidth(), self.dimen.w), math.max(bb:getHeight(), self.dimen.h))
    fitted:blitFrom(bb, 0, 0, 0, 0, bb:getWidth(), bb:getHeight())
    bb:free()
    bb = fitted
  end
  page._bb = bb or self:blankBB()
  return page._bb
end

---The page out of memory, its unsaved changes spilled to a file first. When they cannot be spilled, the page stays
---in memory rather than lose them.
---@param i integer
function NotesWidget:unloadPage(i)
  local page = self.pages[i]
  if not (page and page._bb) then
    return
  end
  if page.modified then
    util.makePath(SPILL_DIR)
    local spill = SPILL_DIR .. "/page-" .. tostring(i) .. ".png"
    if not writeAtomically(spill, function(tmp) page._bb:writePNG(tmp) end) then
      return
    end
    page.spill = spill
  end
  page._bb:free()
  page._bb = nil
end

---All pages out of memory, their spilled changes dropped
function NotesWidget:freePages()
  for _, page in ipairs(self.pages) do
    if page._bb then
      page._bb:free()
      page._bb = nil
    end
    if page.spill then
      os.remove(page.spill)
      page.spill = nil
    end
  end
  self.pages = {}
end

---@param i integer
function NotesWidget:goToPage(i)
  self:finishStroke()
  if self.beforePageChange then
    self.beforePageChange()
  end
  if self.currentPage and self.currentPage ~= i then
    self:unloadPage(self.currentPage)
  end
  self.currentPage = i
  self.lastEvents = {}
  self:setDirty()
end

function NotesWidget:newNotes()
  self.currentPath = nil
  self:forgetUndo()
  self:freePages()
  self.currentPage = nil
  self:newPage()
end

--- @param directory string
function NotesWidget:loadNotes(directory)
  local n_meta = LuaSettings:open(directory .. "/.notes_meta.lua")
  n_meta:readSetting("notes", { pages = {} })
  self.currentPath = directory
  self:forgetUndo()
  self:freePages()
  self.currentPage = nil
  -- Pages counted, not loaded: each one is read when shown. Every page file counts, up to the highest number: a
  -- missing number is a blank page, and the pages after it stay
  local last = 0
  if lfs.attributes(directory, "mode") == "directory" then
    for f in lfs.dir(directory) do
      local n = tonumber(f:match("^page%-([1-9]%d*)%.png$"))
      if n and n > last and lfs.attributes(directory .. "/" .. f, "mode") == "file" then
        last = n
      end
    end
  end
  for i = 1, last do
    local filename = directory .. "/page-" .. tostring(i) .. ".png"
    local meta = n_meta.data.notes.pages[i] or {}
    table.insert(self.pages, {
      file = lfs.attributes(filename, "mode") == "file" and filename or nil,
      modified = false,
      templatePath = meta.templatePath,
      templateEnabled = meta.templateEnabled,
    })
  end
  if #self.pages < 1 then
    self:newPage()
    return
  end
  self:goToPage(1)
end

function NotesWidget:newPage()
  logger.info("[NotesWidget] NewPage")

  ---@type Page
  local page = {
    templatePath = nil,
    templateEnabled = false,
    modified = false,
  };
  if self.pages[#self.pages] then
    page.templatePath = self.pages[#self.pages].templatePath
  end

  table.insert(self.pages, page);
  self:goToPage(#self.pages)
end

function NotesWidget:getPageName()
  return T(_("(%1 of %2)"), self.currentPage, #self.pages)
end

function NotesWidget:clearPage()
  self:finishStroke()
  -- The whole page, its part past the canvas included
  local bb = self:loadPage(self.currentPage)
  local copy = bb:copy()
  self:pushUndo({ page = self.currentPage, tiles = { { x = 0, y = 0, bb = copy } }, bytes = tonumber(copy.stride) * copy:getHeight() })
  bb:paintRectRGB32(0, 0, bb:getWidth(), bb:getHeight(), TRANSPARENT_ALPHA);
  self.pages[self.currentPage].modified = true
  self:changed()
end

---@param page Page
---@return boolean never drawn on, nor read from a file
local function isBlank(page)
  return not page.file and not page.spill and not page.modified
end

function NotesWidget:nextPage()
  if self.currentPage == #self.pages then
    -- A blank last page: no other one after it
    if isBlank(self.pages[self.currentPage]) then
      return
    end
    self:newPage();
  else
    self:goToPage(self.currentPage + 1)
  end
end

function NotesWidget:prevPage()
  if self.currentPage == 1 then
    return
  else
    self:goToPage(self.currentPage - 1)
  end
end

---
---@param dimen Dimension
function NotesWidget:setDirty(dimen)
  UIManager:setDirty(self, function()
    return "ui", dimen or self.dimen
  end);
end

---Saves the notes to a directory: a page already there and not modified since is not written again, a page never
---drawn on is not written, and a file a page was not read from is never overwritten, the page going to the next free
---number instead. Each page is written through a temporary file, renamed once whole and synced. A page that could
---not be written stays modified.
---@param dirPath string
---@return boolean every page saved
function NotesWidget:saveToDir(dirPath)
  logger.dbg("NW: Saving to ", dirPath);
  if not dirPath then
    logger.err("NW: dirPath is mandatory");
    return false;
  end

  local n_meta = LuaSettings:open(dirPath .. "/.notes_meta.lua")
  n_meta:readSetting("notes", { pages = {} })
  local meta = {
    pages = {}
  }
  -- The highest page number in use, by a page in memory or a page file of the folder
  local last = #self.pages
  if lfs.attributes(dirPath, "mode") == "directory" then
    for f in lfs.dir(dirPath) do
      local n = tonumber(f:match("^page%-([1-9]%d*)%.png$"))
      if n and n > last then
        last = n
      end
    end
  end
  local saved = true
  for i, page in ipairs(self.pages) do
    -- Its own file in this folder, else the file of its number
    local filePath = page.file and page.file:match("^(.*)/[^/]*$") == dirPath and page.file
      or dirPath .. "/page-" .. tostring(i) .. ".png"
    local same = page.file == filePath
    local ok = true
    if isBlank(page) then
      -- Never drawn on: not written, the loader shows a missing number as a blank page
      logger.dbg("NW: Blank page not written", filePath)
    else
      if not same and lfs.attributes(filePath, "mode") then
        -- A file this page was not read from, written by someone else: kept, the page goes to the next free number
        repeat
          last = last + 1
          filePath = dirPath .. "/page-" .. tostring(last) .. ".png"
        until not lfs.attributes(filePath, "mode")
        logger.warn("NW: page", i, "saved as", filePath, "another file holds its number")
      end
      if page._bb then
        if page.modified or not same then
          logger.dbg("NW: Writing file", filePath);
          ok = writeAtomically(filePath, function(tmp) page._bb:writePNG(tmp) end)
        end
        -- Its spilled changes, read back into memory, are saved with it
        if ok and page.spill then
          os.remove(page.spill)
          page.spill = nil
        end
      elseif page.spill then
        logger.dbg("NW: Writing file", filePath);
        ok = writeAtomically(filePath, function(tmp) assert(copyFile(page.spill, tmp)) end)
        if ok then
          os.remove(page.spill)
          page.spill = nil
        end
      elseif not same then
        logger.dbg("NW: Writing file", filePath);
        ok = writeAtomically(filePath, function(tmp) assert(copyFile(page.file, tmp)) end)
      end
      if ok then
        page.file = filePath
        page.modified = false
      end
    end
    if not ok then
      saved = false
    end
    meta.pages[tonumber(filePath:match("(%d+)%.png$"))] = {
      templatePath = page.templatePath,
      templateEnabled = page.templateEnabled
    }
  end
  n_meta:saveSetting("notes", meta)
  n_meta:flush()
  self.currentPath = dirPath
  return saved
end

return NotesWidget
