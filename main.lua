--[[
This plugin provides a Handwritten notes
]]

local logger = require("logger")
local Blitbuffer = require("ffi/blitbuffer")
local BD = require("ui/bidi")
local ButtonDialog = require("ui/widget/buttondialog")
local Dispatcher = require("dispatcher")
local FrameContainer = require("ui/widget/container/framecontainer")
local Input = require("device").input
local PathChooser = require("ui/widget/pathchooser")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local IconButton = require("ui/widget/iconbutton")
local InfoMessage = require("ui/widget/infomessage")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Size = require("ui/size")
local _ = require("gettext")
local Screen = require("device").screen
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")

local NotesWidget = require("./widget")
local InputListener = require("./inputlistener")
local home_dir = nil
-- Input:registerEventAdjustHook chains hooks: registered once per run, not once per file browser or reader instance
local event_adjust_hook_registered = false
local ffiutil = require("ffi/util")
local T = ffiutil.template


---@class NotesConfig
---@field last_opened_dir string
---@field templates_dir string
---@field finger_input_enabled boolean
---@field use_finger_as_eraser boolean
---@field auto_save boolean save to the current folder a few seconds after each change, on suspend and on close
---@field pen_width integer in pixels, the eraser three times as wide
---@field black_ink boolean black pen instead of red, for black and white screens
---@field fast_refresh boolean fast refresh while drawing, the stroke refreshed again when it ends

-- Seconds after the last change before an auto-save
local AUTO_SAVE_DELAY = 5
local PEN_WIDTHS = { 2, 3, 4, 6, 8 }

---@class Notes
---@field margin int
---@field notesWidget NotesWidget
---@field title_bar TitleBar
---@field currentPath string
---@field config NotesConfig

---@type Notes
local Notes = WidgetContainer:new {
  name = "notes",
  is_doc_only = false,
}
local notesWidgetInstance = NotesWidget:new();

function Notes:init()
  logger.dbg("Notes:init");
  home_dir = G_reader_settings:readSetting("home_dir")
  self.notesWidget = notesWidgetInstance;
  self.margin = 10;
  self.n_settings = self:readSetting()

  self.config = self.n_settings.data.notes;

  self.notesWidget.fingerInputEnabled = self.config.finger_input_enabled
  self.notesWidget.useFingerAsEraser = self.config.use_finger_as_eraser
  self.notesWidget.penWidth = self.config.pen_width
  self.notesWidget.blackInk = self.config.black_ink
  self.notesWidget.fastRefresh = self.config.fast_refresh
  self.auto_save_callback = function() self:autoSave() end
  self.notesWidget.onModified = function() self:scheduleAutoSave() end
  self.notesWidget.beforePageChange = function() self:autoSave() end

  self.layout = {}
  -- Width inside the frame, its margins and borders: the title bar, the buttons and the canvas
  self.width = self.width or math.floor(math.min(Screen:getWidth(), Screen:getHeight())
    - (self.margin + Size.border.window) * 2)
  self.name = "Notes";
  self.title_bar = TitleBar:new {
    width = self.width,
    with_bottom_line = true,
    title = T(_("Notes %1"), self.notesWidget:getPageName()),
    bottom_v_padding = 0,
    show_parent = self,
    right_icon = "close",
    left_icon = "appbar.menu",
    left_icon_tap_callback = function() self:showMenu() end,
    close_callback = function()
      self:onClose();
    end
  }

  local options = HorizontalGroup:new {
    IconButton:new {
      height = 50,
      icon = "chevron.left",
      callback = function()
        self.notesWidget:prevPage();
        self:updateTitle();
      end
    },
    IconButton:new {
      height = 50,
      icon = "chevron.right",
      callback = function()
        self.notesWidget:nextPage();
        self:updateTitle();
      end
    },
    IconButton:new {
      height = 50,
      icon = "exit",
      callback = function()
        self.notesWidget:clearPage();
        self.notesWidget:setDirty();
      end
    },
    IconButton:new {
      height = 50,
      icon = "align.justify",
      callback = function()
        self.notesWidget:toggleTemplate();
      end
    },
    IconButton:new {
      height = 50,
      icon = "zoom.row",
      callback = function()
        self.notesWidget:toggleEraserEnabled()
      end
    },
    IconButton:new {
      height = 50,
      icon = BD.mirroredUILayout() and "back.top.rtl" or "back.top",
      callback = function()
        self.notesWidget:undo()
      end
    },
  }

  -- The canvas fills the space left in the frame, under the title bar and the buttons, so the frame fits the screen
  self.notesWidget:setCanvasSize(self.width, Screen:getHeight() - (self.margin + Size.border.window) * 2
    - self.title_bar:getSize().h - options:getSize().h)

  self.dialog_frame = FrameContainer:new {
    radius = Size.radius.window,
    bordersize = Size.border.window,
    width = self.width + (self.margin + Size.border.window) * 2,
    padding = 0,
    margin = self.margin,
    background = Blitbuffer.COLOR_WHITE,
    VerticalGroup:new {
      align = "left",
      self.title_bar,
      options,
      self.notesWidget,
    }
  }

  self:onDispatcherRegisterActions()

  self.ui.menu:registerToMainMenu(self)

  if not event_adjust_hook_registered then
    event_adjust_hook_registered = true
    Input:registerEventAdjustHook(
      function(input, event, hook_params)
        InputListener:eventAdjustmentHook(input, event, hook_params)
      end,
      { name = "InputListener Hook Params" });
  end

  InputListener:setListener(function(event)
    -- A menu, a dialog or any window shown above the notes gets the touch, not the canvas below it
    if UIManager:getTopmostVisibleWidget() ~= self.dialog_frame then
      self.notesWidget:leave(event.slot)
      return
    end
    self.notesWidget:touchEventListener(event)
  end, function(slot)
    self.notesWidget:endStroke(slot)
  end);
  logger.dbg("Notes:init registerd EventAdjustHook");

  logger.dbg("***********************Notes:init ***********************************");
end

---@return boolean auto-save on, and a folder to save to: the one the notes were loaded from or saved to,
---kept by the widget, which the file browser and the reader share
function Notes:canAutoSave()
  return self.config.auto_save and self.notesWidget.currentPath ~= nil
end

function Notes:scheduleAutoSave()
  if self:canAutoSave() then
    UIManager:unschedule(self.auto_save_callback)
    UIManager:scheduleIn(AUTO_SAVE_DELAY, self.auto_save_callback)
  end
end

---Saves the changed pages to the current folder, when auto-save is on
function Notes:autoSave()
  UIManager:unschedule(self.auto_save_callback)
  if self:canAutoSave() and self.notesWidget:isModified() then
    logger.dbg("Notes: auto-saving to", self.notesWidget.currentPath)
    self.notesWidget:saveToDir(self.notesWidget.currentPath)
  end
end

function Notes:onFlushSettings()
  self:autoSave()
end

function Notes:onSuspend()
  self:autoSave()
end

function Notes:updateTitle()
  self.title_bar:setTitle(T(_("Notes %1"), self.notesWidget:getPageName()))
end

function Notes:onClose()
  logger.dbg("Notes:onClose");
  self:autoSave()
  self.isRunning = false
  self.notesWidget.isRunning = false
  UIManager:close(self.notesWidget);
  UIManager:close(self.dialog_frame);
  UIManager:setDirty("ui", "full");
  InputListener:cleanupGestureDetector();
end

local first_start = true
function Notes:onNotesStart()
  self.isRunning = true
  self.notesWidget.isRunning = true
  if self.config.last_opened_dir and first_start then
    first_start = false
    self.currentPath = self.config.last_opened_dir
    self.notesWidget:loadNotes(self.currentPath);
  end
  self:updateTitle();
  UIManager:show(self.notesWidget);
  UIManager:show(self.dialog_frame);
  UIManager:setDirty("ui", "full");
  InputListener:setupGestureDetector();
end

function Notes:onRunTest()
  logger.info("Running Tests");
  self.isRunning = true
  self.notesWidget.isRunning = true
  -- self:onNotesStart();
  InputListener:runTest(Input, {});
end

function Notes:onDispatcherRegisterActions()
  Dispatcher:registerAction("show_notes",
    { category = "none", event = "NotesStart", title = _("Show Notes"), general = true })
end

function Notes:addToMainMenu(menu_items)
  menu_items.notes = {
    text = _("Notes"),
    sorting_hint = "tools",
    -- keep_menu_open = true,
    sub_item_table = {
      {
        text = _("Show Notes"),
        callback = function()
          self:onNotesStart()
        end,
      },
      {
        text = _("New Notes"),
        callback = function()
          -- The notes left are saved first, when auto-save is on
          self:autoSave()
          self.config.last_opened_dir = nil
          self.currentPath = nil
          self:saveSetting()
          self.notesWidget:newNotes()
          self:onNotesStart()
        end,
      },
      {
        text = _("Load Notes"),
        separator = true,
        callback = function()
          self:onNotesStart()
          self:getLoadNotesDialog(nil)()
        end,
      },
      {
        text = _("Settings"),
        sub_item_table = {
          {
            text = T(_("Templates dir.: %1"), _(self.config.templates_dir or "not set")),
            callback = function()
              local path_chooser;
              path_chooser = PathChooser:new {
                path = home_dir,
                select_file = false,
                onConfirm = function(dirPath)
                  self.config.templates_dir = dirPath;
                  self:saveSetting()
                end,
              }
              UIManager:show(path_chooser)
            end,
          },
          {
            text = _("Auto-save"),
            help_text = _("Save the notes to their folder a few seconds after each change, on suspend and on close. New notes are saved once by hand first, to choose their folder."),
            checked_func = function() return self.config.auto_save end,
            check_callback_updates_menu = true,
            callback = function(touchmenu_instance)
              self.config.auto_save = not self.config.auto_save
              self:saveSetting()
              self:autoSave()
              touchmenu_instance:updateItems()
            end,
          },
          {
            text_func = function() return T(_("Pen width: %1 px"), self.config.pen_width) end,
            sub_item_table_func = function()
              local items = {}
              for _i, width in ipairs(PEN_WIDTHS) do
                table.insert(items, {
                  text = T(_("%1 px"), width),
                  checked_func = function() return self.config.pen_width == width end,
                  callback = function()
                    self.config.pen_width = width
                    self.notesWidget.penWidth = width
                    self:saveSetting()
                  end,
                })
              end
              return items
            end,
          },
          {
            text = _("Black ink"),
            checked_func = function() return self.config.black_ink end,
            callback = function()
              self.config.black_ink = not self.config.black_ink
              self.notesWidget.blackInk = self.config.black_ink
              self:saveSetting()
            end,
          },
          {
            text = _("Fast refresh while drawing"),
            help_text = _("Refresh the screen faster while drawing, at a lower quality, and refresh the whole stroke again when the pen or finger lifts."),
            checked_func = function() return self.config.fast_refresh end,
            callback = function()
              self.config.fast_refresh = not self.config.fast_refresh
              self.notesWidget.fastRefresh = self.config.fast_refresh
              self:saveSetting()
            end,
          },
          {
            text = _("Finger input"),
            checked_func = function() return self.config.finger_input_enabled end,
            check_callback_updates_menu = true,
            callback = function(touchmenu_instance)
              self.config.finger_input_enabled = not self.config.finger_input_enabled
              self.notesWidget.fingerInputEnabled = self.config.finger_input_enabled
              self:saveSetting()
              touchmenu_instance:updateItems()
            end,
          },
          {
            text = _("Use Finger as Eraser "),
            checked_func = function() return self.config.use_finger_as_eraser end,
            check_callback_updates_menu = true,
            callback = function(touchmenu_instance)
              self.config.use_finger_as_eraser = not self.config.use_finger_as_eraser
              self.notesWidget.useFingerAsEraser = self.config.use_finger_as_eraser
              self:saveSetting()
              touchmenu_instance:updateItems()
            end,
          },
        }
      },
    }
  }
end

function Notes:readSetting()
  local n_settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/notes.lua")
  n_settings:readSetting("notes", {
    last_opened_dir = nil,
    templates_dir = nil,
    finger_input_enabled = true,
    use_finger_as_eraser = false,
    auto_save = false,
    pen_width = 3,
    black_ink = false,
    fast_refresh = false,
  })
  if n_settings.data.notes.finger_input_enabled == nil then
    n_settings.data.notes.finger_input_enabled = true
  end

  if n_settings.data.notes.use_finger_as_eraser == nil then
    n_settings.data.notes.use_finger_as_eraser = false
  end

  if n_settings.data.notes.pen_width == nil then
    n_settings.data.notes.pen_width = 3
  end
  return n_settings
end

function Notes:saveSetting()
  self.n_settings:saveSetting("notes", self.config)
  self.n_settings:flush()
end

function Notes:getLoadNotesDialog(dialog)
  return function()
    if dialog then
      UIManager:close(dialog)
    end
    logger.dbg("NW: Loading saved notes");
    self.notesWidget.isRunning = false;
    local path_chooser = PathChooser:new {
      select_file = false,
      path = home_dir,
      onConfirm = function(dirPath)
        logger.dbg("NW: Selected folder ", dirPath);
        -- The notes left are saved first, when auto-save is on
        self:autoSave()
        self.currentPath = dirPath;
        self.notesWidget.isRunning = true;
        self.notesWidget:loadNotes(self.currentPath);
        self:updateTitle();
        self.config.last_opened_dir = self.currentPath;
        self:saveSetting()
      end,
      onCancel = function()
        self.notesWidget.isRunning = true;
      end
    }
    UIManager:show(path_chooser)
  end
end

---Saves the notes to a folder by hand, and says so when a page could not be written
---@param dirPath string
function Notes:saveByHand(dirPath)
  if not self.notesWidget:saveToDir(dirPath) then
    UIManager:show(InfoMessage:new { text = _("Some pages could not be saved.") })
  end
end

function Notes:showMenu()
  local dialog
  local saveLoadButtons = {
    {
      text = _("Save"),
      callback = function()
        UIManager:close(dialog)
        logger.dbg("NW: Saving");
        if self.currentPath then
          self:saveByHand(self.currentPath);
        else
          self.notesWidget.isRunning = false;
          local path_chooser = PathChooser:new {
            select_file = false,
            path = home_dir,
            onConfirm = function(dirPath)
              logger.dbg("NW: Selected folder ", dirPath);
              self.currentPath = dirPath;
              self.notesWidget.isRunning = true;
              self:saveByHand(self.currentPath);
              self.config.last_opened_dir = self.currentPath;
              self:saveSetting()
            end,
            onCancel = function()
              self.notesWidget.isRunning = true;
            end
          }
          UIManager:show(path_chooser)
        end
      end,
    },
    {
      text = _("Load"),
      callback = self:getLoadNotesDialog(dialog)
    },
  }

  local selectTemplateButton = {
    {
      text = _("Select template"),
      callback = function()
        UIManager:close(dialog)
        local path_chooser;
        path_chooser = PathChooser:new {
          path = self.config.templates_dir or home_dir,
          select_file = true,
          onConfirm = function(dirPath)
            self.notesWidget:setTemplate(dirPath)
          end,
        }
        UIManager:show(path_chooser)
      end,
    },
  }

  dialog = ButtonDialog:new {
    shrink_unneeded_width = true,
    buttons = { saveLoadButtons, selectTemplateButton },
    anchor = function()
      return self.title_bar.left_button.image.dimen
    end,
    modal = true,
  }
  UIManager:show(dialog)
end

return Notes
