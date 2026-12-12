local _, ns = ...

local WHITE_TEX = "Interface\\Buttons\\WHITE8x8"
local BACKDROP = { bgFile = WHITE_TEX, edgeFile = WHITE_TEX, edgeSize = 1 }

local VISIBLE_ROWS = 16
local ROW_HEIGHT = 24
local WINDOW_WIDTH = 660
local WINDOW_HEIGHT = 512

local scannerFrame = nil
local allEntries = {}
local filteredEntries = {}
local scrollOffset = 0
local refreshPending = false
local liveScan
local shoppingEvents = Auctionator.Shopping and Auctionator.Shopping.Tab and Auctionator.Shopping.Tab.Events
local canTrackProgress = Auctionator.EventBus and shoppingEvents
  and shoppingEvents.SearchIncrementalUpdate and shoppingEvents.SearchEnd
local scanStats = { scanned = 0, priced = 0, profName = "Profession", updatedAt = "" }

-- English names of the items that teach recipes, per profession ("Pattern: Mooncloth Robe")
local RECIPE_ITEM_PREFIX = {
  Alchemy = "Recipe", Cooking = "Recipe", Tailoring = "Pattern", Leatherworking = "Pattern",
  Blacksmithing = "Plans", Engineering = "Schematic", Enchanting = "Formula",
  Jewelcrafting = "Design", Inscription = "Technique", ["First Aid"] = "Manual",
}
-- "Pattern: Mooncloth Robe" -> recipeID, for every unlearned recipe of the last scan
local recipeItemNameToID = {}

-- itemID of the item that teaches recipeID, from the saved cache or the client's item cache
local function ResolveRecipeItemID(recipeItems, recipeID, itemName)
  if recipeItems[recipeID] then
    return recipeItems[recipeID]
  end
  local link = select(2, C_Item.GetItemInfo(itemName))
  local itemID = link and C_Item.GetItemInfoInstant(link)
  if itemID then
    recipeItems[recipeID] = itemID
  end
  return itemID
end

local function IsAuctionHouseOpen()
  return (AuctionHouseFrame and AuctionHouseFrame:IsShown())
    or (AuctionFrame and AuctionFrame:IsShown())
end

local function FormatPriceAge(age)
  if age == nil then
    return "|cffffaa00Unknown|r"
  elseif age == 0 then
    return "|cff40ff40Today|r"
  elseif age == 1 then
    return "|cffffffff1 day ago|r"
  elseif age > 7 then
    return string.format("|cffff6644%d days ago (stale)|r", age)
  else
    return string.format("|cffffcc66%d days ago|r", age)
  end
end

local function SetFlatBackdrop(frame, bg, border)
  frame:SetBackdrop(BACKDROP)
  frame:SetBackdropColor(bg[1], bg[2], bg[3], bg[4] or 1)
  frame:SetBackdropBorderColor(border[1], border[2], border[3], border[4] or 1)
end

local function GetCurrentProfessionName()
  if C_TradeSkillUI and C_TradeSkillUI.GetBaseProfessionInfo then
    local info = C_TradeSkillUI.GetBaseProfessionInfo()
    if type(info) == "table" then
      if info.professionName and info.professionName ~= "" then
        return info.professionName
      end
      if info.parentProfessionName and info.parentProfessionName ~= "" then
        return info.parentProfessionName
      end
    end
  end
  return "Profession"
end

-- Cache raw reads only for the duration of one pass, including zeroes.
local function CacheByItemID(read)
  local values = {}
  return function(id)
    if values[id] == nil then
      values[id] = read(id)
    end
    return values[id]
  end
end

-- Both passes need unpriced recipes. A missing schematic must still count in
-- the footer and its teaching item can still be found by name.
local function VisitRecipes(unlearned, visit)
  local T = C_TradeSkillUI
  if not (T and T.GetAllRecipeIDs and T.GetRecipeInfo and T.GetRecipeSchematic) then
    return
  end
  local ids = T.GetAllRecipeIDs()
  if type(ids) ~= "table" then
    return
  end
  local wantLearned = not unlearned
  local prefix = (RECIPE_ITEM_PREFIX[scanStats.profName] or "Recipe") .. ": "
  for _, id in ipairs(ids) do
    local info = T.GetRecipeInfo(id)
    if type(info) == "table" and (info.learned == true) == wantLearned then
      local ok, schematic = pcall(T.GetRecipeSchematic, id, false)
      local slots = ok and type(schematic) == "table" and schematic.reagentSlotSchematics
      if not slots or #slots == 0 then
        schematic = nil
      end
      local itemName = unlearned and info.name and (prefix .. info.name) or nil
      visit(id, info, schematic, itemName)
    end
  end
end

local function ScanRecipes()
  refreshPending = false
  allEntries = {}
  recipeItemNameToID = {}
  scanStats.scanned = 0
  scanStats.profName = GetCurrentProfessionName()
  scanStats.updatedAt = date("%H:%M:%S")
  local db = ns.GetDB()
  local items = {
    GetBagCount = CacheByItemID(ns.GetBagCount),
    GetUnitPrice = CacheByItemID(ns.GetUnitPrice),
  }

  VisitRecipes(db.filterMode == "unlearned", function(id, info, schematic, itemName)
    scanStats.scanned = scanStats.scanned + 1
    local itemID
    if itemName then
      recipeItemNameToID[itemName] = id
      itemID = ResolveRecipeItemID(db.recipeItems, id, itemName)
    end
    if not schematic then
      return
    end

    local entry = ns.EvaluateRecipe(info, schematic, nil, items)
    if not entry then
      return
    end
    entry.recipeInfo = info
    entry.age = ns.GetPriceAge(entry.output)
    entry.name = info.name or ("Recipe #" .. id)
    entry.icon = info.icon or schematic.icon
    entry.cashProfit = ns.CalculateProfit(entry.ahPrice, entry.missingCost, entry.outputCount)
    entry.trueProfit = ns.CalculateProfit(entry.ahPrice, entry.fullCost, entry.outputCount)

    local recipeCost = itemID and items.GetUnitPrice(itemID) or 0
    entry.recipeItemName = itemName
    entry.recipeCost = recipeCost > 0 and recipeCost or math.huge
    entry.payback = math.huge
    if recipeCost > 0 and entry.trueProfit > 0 and not entry.hasUnknownFullPrice then
      entry.payback = math.ceil(recipeCost / entry.trueProfit)
    end
    table.insert(allEntries, entry)
  end)
  scanStats.priced = #allEntries
end

local function ApplyFilterAndSort()
  local db = ns.GetDB()
  local excludedByProfit = false
  filteredEntries = {}

  for _, entry in ipairs(allEntries) do
    local matches = (db.filterMode ~= "have" or entry.hasAnyMat)
      and (db.filterMode ~= "ready" or entry.isReady)
    local profitable = not entry.hasUnknownFullPrice and entry.trueProfit > 0
    if matches and db.onlyTrueProfit and not profitable then
      excludedByProfit = true
    elseif matches then
      table.insert(filteredEntries, entry)
    end
  end

  local key = db.sortKey or "cashProfit"
  local desc = (db.sortDesc ~= false)

  table.sort(filteredEntries, function(a, b)
    local va = a[key]
    local vb = b[key]
    if va == vb then
      if a.cashProfit ~= b.cashProfit then
        return a.cashProfit > b.cashProfit
      end
      return a.name < b.name
    end
    -- math.huge marks an unknown recipe cost / payback: keep it last in both directions
    if va == math.huge or vb == math.huge then
      return vb == math.huge
    end
    if desc then
      return va > vb
    else
      return va < vb
    end
  end)
  return excludedByProfit
end

local function ShowRowTooltip(row, entry)
  GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
  GameTooltip:SetText(entry.name, 1, 0.82, 0)

  local afterCut = (Auctionator.Constants and Auctionator.Constants.AfterAHCut) or 0.95
  local netSale = math.floor(entry.ahPrice * entry.outputCount * afterCut + 0.5)

  if entry.outputCount > 1 then
    GameTooltip:AddDoubleLine(
      string.format("AH Sale (%dx, after 5%% cut):", entry.outputCount),
      ns.FormatMoney(netSale),
      0.85, 0.85, 0.85, 1, 1, 1
    )
  else
    GameTooltip:AddDoubleLine("AH Sale (after 5% cut):", ns.FormatMoney(netSale), 0.85, 0.85, 0.85, 1, 1, 1)
  end

  GameTooltip:AddDoubleLine("Full Craft Cost:", ns.FormatMoney(entry.fullCost), 0.85, 0.85, 0.85, 1, 1, 1)
  GameTooltip:AddDoubleLine("Price of missing mats:", ns.FormatMoney(entry.missingCost), 0.4, 0.85, 0.94, 1, 0.72, 0.3)
  GameTooltip:AddDoubleLine("Cash Profit:", ns.FormatSignedMoney(entry.cashProfit, GREEN_FONT_COLOR), 0.4, 0.85, 0.94, 1, 1, 1)
  GameTooltip:AddDoubleLine("True Profit (all mats):", ns.FormatSignedMoney(entry.trueProfit, WHITE_FONT_COLOR), 0.85, 0.85, 0.85, 1, 1, 1)
  GameTooltip:AddDoubleLine("AH Price Age:", FormatPriceAge(entry.age), 0.75, 0.75, 0.75, 1, 1, 1)

  if entry.recipeItemName then
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine(entry.recipeItemName, 1, 0.82, 0)
    if entry.recipeCost == math.huge then
      GameTooltip:AddLine("Recipe price unknown. Open the Auction House and click 'Scan AH' in this tab to look it up.", 1, 0.65, 0.2, true)
    else
      GameTooltip:AddDoubleLine("Recipe Cost (AH/vendor):", ns.FormatMoney(entry.recipeCost), 0.85, 0.85, 0.85, 1, 1, 1)
      if entry.payback == math.huge and entry.hasUnknownFullPrice then
        GameTooltip:AddDoubleLine("Payback:", "unknown (unpriced mat)", 0.85, 0.85, 0.85, 1, 0.65, 0.2)
      elseif entry.payback == math.huge then
        GameTooltip:AddDoubleLine("Payback:", "never (no profit)", 0.85, 0.85, 0.85, 1, 0.4, 0.3)
      else
        GameTooltip:AddDoubleLine("Payback:", string.format("%d crafts", entry.payback), 0.85, 0.85, 0.85, 1, 1, 1)
      end
    end
  end

  if entry.breakdown and #entry.breakdown > 0 then
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Reagents (bags only):", 1, 0.82, 0)
    for _, part in ipairs(entry.breakdown) do
      local itemName = (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(part.itemID)) or ("Item #" .. tostring(part.itemID))
      local left = string.format("  %d/%d %s", part.usedFromBags, part.needed, itemName)
      local right
      if part.missing == 0 and part.unitPrice == 0 then
        right = "|cff40ff40In bags|r |cffffaa00(no price)|r"
      elseif part.missing == 0 then
        right = "|cff40ff40In bags|r"
      elseif part.unitPrice == 0 then
        right = "|cffffaa00No price|r"
      else
        right = string.format("Buy %d = %s", part.missing, ns.FormatMoney(part.missing * part.unitPrice))
      end
      GameTooltip:AddDoubleLine(left, right, 0.9, 0.9, 0.9, 1, 1, 1)
    end
  end

  if entry.hasUnknownMissingPrice then
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Note: One or more missing reagents have no AH/vendor price in Auctionator.", 1, 0.65, 0.2, true)
  elseif entry.hasUnknownFullPrice then
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Note: One or more owned reagents have no AH/vendor price in Auctionator; True Profit may be overstated.", 1, 0.65, 0.2, true)
  end

  GameTooltip:AddLine(" ")
  GameTooltip:AddLine("Click to select this recipe in the Professions window.", 0.6, 0.85, 1)
  GameTooltip:Show()
end

local function SelectRecipeInProfessions(entry)
  if not (ProfessionsFrame and ProfessionsFrame:IsShown() and ProfessionsFrame.CraftingPage) then
    return
  end
  local craftingPage = ProfessionsFrame.CraftingPage
  if craftingPage.SelectRecipe and entry.recipeInfo then
    craftingPage:SelectRecipe(entry.recipeInfo)
  end
end

local function UpdateHeaderHighlights()
  if not scannerFrame then
    return
  end
  local db = ns.GetDB()
  local arrow = db.sortDesc and " (v)" or " (^)"
  local unlearned = db.filterMode == "unlearned"

  for _, col in ipairs(scannerFrame.headerButtons) do
    col.sortKey = unlearned and col.def.ukey or col.def.key
    local label = unlearned and col.def.ulabel or col.def.label
    if db.sortKey == col.sortKey then
      col.Text:SetText("|cff66d9ef" .. label .. arrow .. "|r")
    else
      col.Text:SetText("|cffcccccc" .. label .. "|r")
    end
  end

  for mode, btn in pairs(scannerFrame.filterButtons) do
    if db.filterMode == mode then
      SetFlatBackdrop(btn, { 0.14, 0.34, 0.44, 1 }, { 0.4, 0.85, 0.94, 1 })
      btn.Text:SetTextColor(1, 1, 1)
    else
      SetFlatBackdrop(btn, { 0.11, 0.12, 0.15, 1 }, { 0.25, 0.28, 0.32, 1 })
      btn.Text:SetTextColor(0.75, 0.78, 0.82)
    end
  end

  scannerFrame.trueProfitCheck:SetChecked(db.onlyTrueProfit)
end

local function RenderRows()
  if not scannerFrame then
    return
  end

  local total = #filteredEntries
  local maxOffset = math.max(0, total - VISIBLE_ROWS)
  if scrollOffset > maxOffset then
    scrollOffset = maxOffset
  end

  -- Update scrollbar thumb
  local track = scannerFrame.scrollTrack
  local thumb = scannerFrame.scrollThumb
  if maxOffset <= 0 then
    thumb:Hide()
  else
    thumb:Show()
    local trackH = track:GetHeight()
    local thumbH = math.max(24, math.floor(trackH * (VISIBLE_ROWS / total)))
    thumb:SetHeight(thumbH)
    local travel = trackH - thumbH
    local yOffset = math.floor((scrollOffset / maxOffset) * travel + 0.5)
    thumb:ClearAllPoints()
    thumb:SetPoint("TOP", track, "TOP", 0, -yOffset)
  end

  for i = 1, VISIBLE_ROWS do
    local row = scannerFrame.rows[i]
    local entry = filteredEntries[scrollOffset + i]
    if entry then
      row.entry = entry
      row.Icon:SetTexture(entry.icon or 134400)

      local badge = ""
      if entry.isReady then
        badge = " |cff40ff40[Ready]|r"
      elseif entry.hasAnyMat then
        badge = string.format(" |cff66d9ef[%d/%d]|r", entry.ownedUnits, entry.totalUnits)
      end

      local warn = (entry.hasUnknownMissingPrice or entry.hasUnknownFullPrice) and " |cffffaa00(?)|r" or ""
      row.Name:SetText(entry.name .. badge .. warn)

      if entry.recipeItemName then
        -- Not Learned columns: Recipe Cost | Profit/Craft | Payback
        if entry.recipeCost == math.huge then
          row.Missing:SetText("|cff888888Not found|r")
        else
          row.Missing:SetText(ns.COST_COLOR .. ns.FormatMoney(entry.recipeCost) .. ns.COLOR_END)
        end
        row.CashProfit:SetText(ns.FormatSignedMoney(entry.trueProfit, GREEN_FONT_COLOR))
        if entry.payback == math.huge then
          row.TrueProfit:SetText("|cff888888-|r")
        else
          row.TrueProfit:SetText(string.format("%d crafts", entry.payback))
        end
      else
        row.CashProfit:SetText(ns.FormatSignedMoney(entry.cashProfit, GREEN_FONT_COLOR))
        row.TrueProfit:SetText(ns.FormatSignedMoney(entry.trueProfit, WHITE_FONT_COLOR))
        if entry.hasUnknownMissingPrice and entry.missingCost == 0 then
          row.Missing:SetText(ns.COST_COLOR .. "Unpriced" .. ns.COLOR_END)
        elseif entry.isReady and entry.missingCost == 0 then
          row.Missing:SetText(GREEN_FONT_COLOR:WrapTextInColorCode(ns.FormatMoney(0)))
        else
          row.Missing:SetText(ns.COST_COLOR .. ns.FormatMoney(entry.missingCost) .. ns.COLOR_END)
        end
      end

      if (scrollOffset + i) % 2 == 0 then
        row.Bg:SetColorTexture(0.09, 0.10, 0.13, 0.9)
      else
        row.Bg:SetColorTexture(0.06, 0.07, 0.09, 0.9)
      end
      row:Show()
      if GameTooltip:IsOwned(row) then
        ShowRowTooltip(row, entry)
      end
    else
      row.entry = nil
      row:Hide()
      if GameTooltip:IsOwned(row) then
        GameTooltip:Hide()
      end
    end
  end
end

local function UpdateFooter(note)
  if note then
    scannerFrame.footerText:SetText(note)
    return
  end
  local category = ns.GetDB().filterMode == "unlearned" and "not learned" or "learned"
  scannerFrame.footerText:SetText(string.format(
    "Showing %d recipes (%d priced / %d %s)  |  Updated %s  |  Click a recipe to select",
    #filteredEntries, scanStats.priced, scanStats.scanned, category, scanStats.updatedAt
  ))
end

local function RenderList()
  local excludedByProfit = ApplyFilterAndSort()
  RenderRows()
  if #filteredEntries == 0 then
    local mode = ns.GetDB().filterMode
    if scanStats.priced == 0 and mode == "unlearned" then
      scannerFrame.emptyText:SetText("No AH prices yet for recipes you have not learned.\nOpen the Auction House and click 'Scan AH'.")
    elseif scanStats.priced == 0 then
      scannerFrame.emptyText:SetText("No Auctionator prices found for learned recipes.\nRun an Auctionator Scan at the Auction House first.")
    elseif excludedByProfit then
      scannerFrame.emptyText:SetText("No matching recipes have a known positive profit.\nTurn off 'Profit > 0 only' to see them.")
    elseif mode == "have" then
      scannerFrame.emptyText:SetText("No priced recipes match materials currently in your bags.\nClick 'All Recipes' to view every profitable craft.")
    elseif mode == "ready" then
      scannerFrame.emptyText:SetText("No priced recipes have 100% of their materials in your bags right now.")
    else
      scannerFrame.emptyText:SetText("No recipes match the current filters.")
    end
    scannerFrame.emptyText:Show()
  else
    scannerFrame.emptyText:Hide()
  end

  scannerFrame.titleText:SetText("Best Crafts - " .. scanStats.profName)
  if not liveScan then
    UpdateFooter()
  end
  UpdateHeaderHighlights()
end

local function FullRescanAndRender()
  ScanRecipes()
  RenderList()
end

local function UpdateScanButtonLabel()
  if scannerFrame then
    scannerFrame.scanBtn:SetText(IsAuctionHouseOpen() and "Scan AH" or "Refresh")
  end
end

local function TriggerLiveAHScan()
  liveScan = nil
  if not IsAuctionHouseOpen() then
    FullRescanAndRender()
    UpdateFooter("Refreshed from cache (open the Auction House to scan live AH prices)")
    return
  end
  if not (Auctionator and Auctionator.API and Auctionator.API.v1 and Auctionator.API.v1.MultiSearchExact) then
    FullRescanAndRender()
    return
  end

  local mode = ns.GetDB().filterMode
  local items = { GetBagCount = CacheByItemID(ns.GetBagCount) }
  local recipeItemNames = {}
  local seenItemIDs = {}
  local itemsToLoad = {}
  local continuableContainer = ContinuableContainer:Create()

  local function AddItemID(itemID)
    if type(itemID) == "number" and itemID > 0 and not seenItemIDs[itemID] then
      seenItemIDs[itemID] = true
      table.insert(itemsToLoad, itemID)
      continuableContainer:AddContinuable(Item:CreateFromItemID(itemID))
    end
  end

  VisitRecipes(mode == "unlearned", function(_, info, schematic, itemName)
    if itemName then
      table.insert(recipeItemNames, itemName)
    end
    if not schematic then
      return
    end
    -- Only these filters depend on bags. Never require a price to search for one.
    if mode == "have" or mode == "ready" then
      local cost = ns.CalculateCosts(schematic, nil, items, info.isEnchantingRecipe)
      if not cost.hasAnyMat or (mode == "ready" and not cost.isReady) then
        return
      end
    end

    if info.isEnchantingRecipe then
      AddItemID(ns.GetRecipeOutput(info, schematic))
    else
      AddItemID(schematic.outputItemID)
    end
    for _, slot in ipairs(schematic.reagentSlotSchematics) do
      if ns.IsBasicReagentSlot(slot) and slot.reagents then
        for _, reagent in ipairs(slot.reagents) do
          AddItemID(reagent.itemID)
        end
      end
    end
  end)

  if #itemsToLoad == 0 and #recipeItemNames == 0 then
    FullRescanAndRender()
    UpdateFooter("No matching recipes to scan in current filter.")
    return
  end

  -- Identity also cancels pending item loads when a newer scan replaces this one.
  local request = { phase = "loading" }
  liveScan = request

  local function StartSearch()
    if liveScan ~= request then
      return
    end
    if not IsAuctionHouseOpen() then
      liveScan = nil
      FullRescanAndRender()
      return
    end

    local seenNames = {}
    local searchNames = {}
    for _, itemID in ipairs(itemsToLoad) do
      local itemInfo = { C_Item.GetItemInfo(itemID) }
      local name = itemInfo[1]
      local isBound = Auctionator.Utilities and Auctionator.Utilities.IsBound and Auctionator.Utilities.IsBound(itemInfo)
      if name and name ~= "" and not isBound and not seenNames[name] then
        if not name:match("[;^]") and not name:match('^%s*".*"%s*$') then
          seenNames[name] = true
          table.insert(searchNames, name)
        end
      end
    end

    for _, name in ipairs(recipeItemNames) do
      if not seenNames[name] then
        seenNames[name] = true
        table.insert(searchNames, name)
      end
    end

    if #searchNames == 0 then
      liveScan = nil
      FullRescanAndRender()
      return
    end

    table.sort(searchNames)
    request.phase = "starting"
    UpdateFooter(string.format("|cff66d9efScanning %d items live on AH via Auctionator...|r", #searchNames))
    local ok, err = pcall(Auctionator.API.v1.MultiSearchExact, "Best Crafts", searchNames)
    if not ok then
      liveScan = nil
      UpdateFooter("|cffff6644AH scan failed: " .. tostring(err) .. "|r")
    elseif not canTrackProgress then
      liveScan = nil
      UpdateFooter("Search sent to Auctionator.")
    else
      request.phase = "running"
    end
  end

  if #itemsToLoad == 0 then
    StartSearch()
  else
    UpdateFooter(string.format("|cff66d9efPreparing live AH scan for %d items...|r", #itemsToLoad))
    continuableContainer:ContinueOnLoad(StartSearch)
  end
end

local function CreateFilterButton(parent, label, mode, width)
  local btn = CreateFrame("Button", nil, parent, "BackdropTemplate")
  btn:SetSize(width, 22)
  btn.Text = btn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  btn.Text:SetPoint("CENTER")
  btn.Text:SetText(label)
  btn:SetScript("OnClick", function()
    local db = ns.GetDB()
    local changeTab = (mode == "unlearned") ~= (db.filterMode == "unlearned")
    if changeTab then
      db.sortKey = (mode == "unlearned") and "payback" or "cashProfit"
      db.sortDesc = (mode ~= "unlearned")
    end
    db.filterMode = mode
    scrollOffset = 0
    if changeTab or refreshPending then
      ScanRecipes()
    end
    RenderList()
  end)
  return btn
end

local function PositionWindowNearProfessions(win)
  win:ClearAllPoints()
  if ProfessionsFrame and ProfessionsFrame:IsShown() then
    local rightSpace = (UIParent:GetRight() or 1200) - (ProfessionsFrame:GetRight() or 800)
    if rightSpace >= WINDOW_WIDTH + 12 then
      win:SetPoint("TOPLEFT", ProfessionsFrame, "TOPRIGHT", 6, 0)
      return
    end
    local leftSpace = ProfessionsFrame:GetLeft() or 0
    if leftSpace >= WINDOW_WIDTH + 12 then
      win:SetPoint("TOPRIGHT", ProfessionsFrame, "TOPLEFT", -6, 0)
      return
    end
  end
  win:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
end

local function CreateScannerWindow()
  if scannerFrame then
    return scannerFrame
  end

  local win = CreateFrame("Frame", "OwnedMatsListFrame", UIParent, "BackdropTemplate")
  win:SetSize(WINDOW_WIDTH, WINDOW_HEIGHT)
  win:SetFrameStrata("HIGH")
  win:SetClampedToScreen(true)
  win:SetMovable(true)
  win:EnableMouse(true)
  win:RegisterForDrag("LeftButton")
  win:SetScript("OnDragStart", win.StartMoving)
  win:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    self.userMoved = true
  end)
  win:SetScript("OnHide", function()
    liveScan = nil
  end)
  SetFlatBackdrop(win, { 0.055, 0.065, 0.085, 0.97 }, { 0.25, 0.30, 0.36, 1 })

  table.insert(UISpecialFrames, "OwnedMatsListFrame")

  -- Title bar
  local header = CreateFrame("Frame", nil, win, "BackdropTemplate")
  header:SetPoint("TOPLEFT", win, "TOPLEFT", 1, -1)
  header:SetPoint("TOPRIGHT", win, "TOPRIGHT", -1, -1)
  header:SetHeight(30)
  SetFlatBackdrop(header, { 0.09, 0.11, 0.15, 1 }, { 0.2, 0.24, 0.3, 1 })

  local titleText = header:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  titleText:SetPoint("LEFT", header, "LEFT", 12, 0)
  titleText:SetTextColor(0.4, 0.85, 0.94)
  titleText:SetText("Best Crafts")
  win.titleText = titleText

  local closeBtn = CreateFrame("Button", nil, header, "UIPanelCloseButtonNoScripts")
  closeBtn:SetPoint("RIGHT", header, "RIGHT", -2, 0)
  closeBtn:SetScript("OnClick", function()
    win:Hide()
  end)

  local scanBtn = CreateFrame("Button", nil, header, "UIPanelButtonTemplate")
  scanBtn:SetSize(82, 20)
  scanBtn:SetPoint("RIGHT", closeBtn, "LEFT", -6, 0)
  scanBtn:SetText(IsAuctionHouseOpen() and "Scan AH" or "Refresh")
  scanBtn:SetScript("OnClick", TriggerLiveAHScan)
  scanBtn:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_BOTTOMLEFT")
    if IsAuctionHouseOpen() then
      GameTooltip:SetText("Live AH Scan", 0.4, 0.85, 0.94)
      GameTooltip:AddLine("Queries the live Auction House via Auctionator for all recipes and reagents in your current filter (Have Mats / Ready / All) and updates profits in real time.", 1, 1, 1, true)
    else
      GameTooltip:SetText("Refresh from Cache", 1, 0.82, 0)
      GameTooltip:AddLine("Recalculates recipes from your bags and Auctionator's saved prices. Open the Auction House to run a live AH scan.", 1, 1, 1, true)
    end
    GameTooltip:Show()
  end)
  scanBtn:SetScript("OnLeave", function()
    GameTooltip:Hide()
  end)
  win.scanBtn = scanBtn

  -- Filter bar
  local filterBar = CreateFrame("Frame", nil, win)
  filterBar:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 10, -8)
  filterBar:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", -10, -8)
  filterBar:SetHeight(24)

  win.filterButtons = {}
  local btnHave = CreateFilterButton(filterBar, "Have Mats", "have", 86)
  btnHave:SetPoint("LEFT", filterBar, "LEFT", 0, 0)
  win.filterButtons["have"] = btnHave

  local btnReady = CreateFilterButton(filterBar, "Ready Only", "ready", 88)
  btnReady:SetPoint("LEFT", btnHave, "RIGHT", 6, 0)
  win.filterButtons["ready"] = btnReady

  local btnAll = CreateFilterButton(filterBar, "All Recipes", "all", 88)
  btnAll:SetPoint("LEFT", btnReady, "RIGHT", 6, 0)
  win.filterButtons["all"] = btnAll

  local btnUnlearned = CreateFilterButton(filterBar, "Not Learned", "unlearned", 92)
  btnUnlearned:SetPoint("LEFT", btnAll, "RIGHT", 6, 0)
  btnUnlearned:HookScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
    GameTooltip:SetText("Recipes you have not learned", 0.4, 0.85, 0.94)
    GameTooltip:AddLine("Profit per craft (all mats bought), the price of the recipe item on the AH or at a vendor, and how many crafts pay it back. Click 'Scan AH' at the Auction House to fetch prices.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  btnUnlearned:HookScript("OnLeave", function()
    GameTooltip:Hide()
  end)
  win.filterButtons["unlearned"] = btnUnlearned

  local trueProfitCheck = CreateFrame("CheckButton", nil, filterBar, "UICheckButtonTemplate")
  trueProfitCheck:SetSize(22, 22)
  trueProfitCheck:SetPoint("LEFT", btnUnlearned, "RIGHT", 12, 0)
  trueProfitCheck:SetScript("OnClick", function(self)
    local db = ns.GetDB()
    db.onlyTrueProfit = self:GetChecked() and true or false
    scrollOffset = 0
    RenderList()
  end)
  win.trueProfitCheck = trueProfitCheck

  local checkLabel = filterBar:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  checkLabel:SetPoint("LEFT", trueProfitCheck, "RIGHT", 2, 0)
  checkLabel:SetText("Profit > 0 only")

  -- Column headers
  local colHeader = CreateFrame("Frame", nil, win, "BackdropTemplate")
  colHeader:SetPoint("TOPLEFT", filterBar, "BOTTOMLEFT", 0, -8)
  colHeader:SetPoint("TOPRIGHT", filterBar, "BOTTOMRIGHT", 0, -8)
  colHeader:SetHeight(22)
  SetFlatBackdrop(colHeader, { 0.11, 0.13, 0.17, 1 }, { 0.22, 0.26, 0.32, 1 })

  local columns = {
    { key = "name", label = "Recipe", ukey = "name", ulabel = "Recipe", x = 8, width = 266, justify = "LEFT" },
    { key = "missingCost", label = "Missing Mats", ukey = "recipeCost", ulabel = "Recipe Cost", x = 278, width = 108, justify = "RIGHT" },
    { key = "cashProfit", label = "Cash Profit", ukey = "trueProfit", ulabel = "Profit/Craft", x = 392, width = 112, justify = "RIGHT" },
    { key = "trueProfit", label = "True Profit", ukey = "payback", ulabel = "Payback", x = 510, width = 108, justify = "RIGHT" },
  }

  win.headerButtons = {}
  for _, col in ipairs(columns) do
    local hb = CreateFrame("Button", nil, colHeader)
    hb:SetPoint("LEFT", colHeader, "LEFT", col.x, 0)
    hb:SetSize(col.width, 22)
    hb.sortKey = col.key
    hb.def = col

    local t = hb:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    t:SetAllPoints(hb)
    t:SetJustifyH(col.justify)
    hb.Text = t

    hb:SetScript("OnClick", function()
      local db = ns.GetDB()
      local key = hb.sortKey
      if db.sortKey == key then
        db.sortDesc = not db.sortDesc
      else
        db.sortKey = key
        db.sortDesc = not (key == "name" or key == "missingCost" or key == "recipeCost" or key == "payback")
      end
      scrollOffset = 0
      RenderList()
    end)

    table.insert(win.headerButtons, hb)
  end

  -- List container
  local listBox = CreateFrame("Frame", nil, win, "BackdropTemplate")
  listBox:SetPoint("TOPLEFT", colHeader, "BOTTOMLEFT", 0, -2)
  listBox:SetPoint("TOPRIGHT", colHeader, "BOTTOMRIGHT", 0, -2)
  listBox:SetHeight(VISIBLE_ROWS * ROW_HEIGHT + 2)
  SetFlatBackdrop(listBox, { 0.045, 0.052, 0.068, 1 }, { 0.2, 0.24, 0.3, 1 })
  listBox:EnableMouseWheel(true)
  listBox:SetScript("OnMouseWheel", function(_, delta)
    local maxOffset = math.max(0, #filteredEntries - VISIBLE_ROWS)
    scrollOffset = math.max(0, math.min(maxOffset, scrollOffset - delta * 2))
    RenderRows()
  end)

  -- Scrollbar track + thumb
  local scrollTrack = CreateFrame("Frame", nil, listBox, "BackdropTemplate")
  scrollTrack:SetPoint("TOPRIGHT", listBox, "TOPRIGHT", -3, -3)
  scrollTrack:SetPoint("BOTTOMRIGHT", listBox, "BOTTOMRIGHT", -3, 3)
  scrollTrack:SetWidth(8)
  SetFlatBackdrop(scrollTrack, { 0.08, 0.09, 0.12, 1 }, { 0.16, 0.19, 0.24, 1 })
  win.scrollTrack = scrollTrack

  local scrollThumb = scrollTrack:CreateTexture(nil, "OVERLAY")
  scrollThumb:SetWidth(6)
  scrollThumb:SetColorTexture(0.4, 0.85, 0.94, 0.75)
  scrollThumb:Hide()
  win.scrollThumb = scrollThumb

  -- Empty state text
  local emptyText = listBox:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  emptyText:SetPoint("CENTER", listBox, "CENTER", 0, 0)
  emptyText:SetJustifyH("CENTER")
  emptyText:SetTextColor(0.7, 0.74, 0.8)
  emptyText:Hide()
  win.emptyText = emptyText

  -- Rows
  win.rows = {}
  for i = 1, VISIBLE_ROWS do
    local row = CreateFrame("Button", nil, listBox)
    row:SetPoint("TOPLEFT", listBox, "TOPLEFT", 1, -1 - (i - 1) * ROW_HEIGHT)
    row:SetPoint("TOPRIGHT", listBox, "TOPRIGHT", -14, -1 - (i - 1) * ROW_HEIGHT)
    row:SetHeight(ROW_HEIGHT)

    local bg = row:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(row)
    row.Bg = bg

    local hl = row:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints(row)
    hl:SetColorTexture(0.22, 0.48, 0.62, 0.35)

    local icon = row:CreateTexture(nil, "ARTWORK")
    icon:SetSize(18, 18)
    icon:SetPoint("LEFT", row, "LEFT", 6, 0)
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    row.Icon = icon

    local name = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    name:SetPoint("LEFT", icon, "RIGHT", 6, 0)
    name:SetWidth(240)
    name:SetJustifyH("LEFT")
    name:SetWordWrap(false)
    row.Name = name

    local missing = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    missing:SetPoint("LEFT", row, "LEFT", 277, 0)
    missing:SetWidth(108)
    missing:SetJustifyH("RIGHT")
    row.Missing = missing

    local cashProfit = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    cashProfit:SetPoint("LEFT", row, "LEFT", 391, 0)
    cashProfit:SetWidth(112)
    cashProfit:SetJustifyH("RIGHT")
    row.CashProfit = cashProfit

    local trueProfit = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    trueProfit:SetPoint("LEFT", row, "LEFT", 509, 0)
    trueProfit:SetWidth(108)
    trueProfit:SetJustifyH("RIGHT")
    row.TrueProfit = trueProfit

    row:SetScript("OnEnter", function(self)
      if self.entry then
        ShowRowTooltip(self, self.entry)
      end
    end)
    row:SetScript("OnLeave", function()
      GameTooltip:Hide()
    end)
    row:SetScript("OnClick", function(self)
      if self.entry then
        SelectRecipeInProfessions(self.entry)
      end
    end)

    row:Hide()
    win.rows[i] = row
  end

  -- Footer
  local footerText = win:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  footerText:SetPoint("BOTTOMLEFT", win, "BOTTOMLEFT", 12, 8)
  footerText:SetPoint("BOTTOMRIGHT", win, "BOTTOMRIGHT", -12, 8)
  footerText:SetJustifyH("LEFT")
  win.footerText = footerText

  win:Hide()
  scannerFrame = win
  return win
end

function ns.UpdateScannerAHState()
  UpdateScanButtonLabel()
  if liveScan and not IsAuctionHouseOpen() then
    liveScan = nil
    UpdateFooter()
  end
end

-- Bag events, auction prices and newly identified recipes often arrive together.
function ns.ScheduleScannerRefresh()
  if refreshPending or not scannerFrame or not scannerFrame:IsShown() then
    return
  end
  refreshPending = true
  C_Timer.After(0.2, function()
    if not refreshPending then
      return
    end
    refreshPending = false
    if scannerFrame:IsShown() then
      ns.UpdateScannerAHState()
      FullRescanAndRender()
    end
  end)
end

function ns.HideScannerWindow()
  if scannerFrame and scannerFrame:IsShown() then
    scannerFrame:Hide()
  end
end

function ns.ToggleScannerWindow()
  if not (ProfessionsFrame and ProfessionsFrame:IsShown()) then
    print("|cff66d9efOwnedMats:|r Open a profession window first to scan its recipes.")
    return
  end

  local win = CreateScannerWindow()
  if win:IsShown() then
    win:Hide()
    return
  end

  if not win.userMoved then
    PositionWindowNearProfessions(win)
  end
  scrollOffset = 0
  UpdateScanButtonLabel()
  FullRescanAndRender()
  win:Show()
end

-- Learn recipe item IDs from any AH browse result (our Scan AH or a manual search):
-- the recipe API does not say which item teaches a recipe, so we match by item name.
local function MapRecipeItem(itemID, name)
  local recipeID = recipeItemNameToID[name]
  if not recipeID then
    return
  end
  local items = ns.GetDB().recipeItems
  if items[recipeID] ~= itemID then
    items[recipeID] = itemID
    ns.ScheduleScannerRefresh()
  end
end

local function CaptureRecipeItems(results)
  if type(results) ~= "table" or next(recipeItemNameToID) == nil then
    return
  end
  for _, result in ipairs(results) do
    local itemID = result.itemKey and result.itemKey.itemID
    local name = itemID and C_Item.GetItemNameByID(itemID)
    if name then
      MapRecipeItem(itemID, name)
    elseif itemID then
      -- Name not cached yet: map it once the client has loaded the item
      Item:CreateFromItemID(itemID):ContinueOnItemLoad(function()
        MapRecipeItem(itemID, C_Item.GetItemNameByID(itemID))
      end)
    end
  end
end

local ahEventFrame = CreateFrame("Frame")
ahEventFrame:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
ahEventFrame:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_ADDED")
ahEventFrame:SetScript("OnEvent", function(_, event, added)
  if event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
    CaptureRecipeItems(added)
  elseif C_AuctionHouse and C_AuctionHouse.GetBrowseResults then
    CaptureRecipeItems(C_AuctionHouse.GetBrowseResults())
  end
end)

-- Auctionator draws the scan progress in its Shopping tab, which our window covers,
-- so mirror it in the footer while our Scan AH runs.
if canTrackProgress then
  Auctionator.EventBus:Register({
    ReceiveEvent = function(_, eventName, _, total, current)
      if not liveScan or liveScan.phase == "loading" then
        return
      end
      if eventName == shoppingEvents.SearchEnd then
        -- MultiSearchExact can synchronously end the previous Shopping search
        -- before the first progress update for our new one.
        if liveScan.phase == "running" then
          liveScan = nil
          UpdateFooter()
        end
      else
        liveScan.phase = "running"
        UpdateFooter(string.format("|cff66d9efScanning AH: item %d / %d...|r", current, total))
      end
    end,
  }, { shoppingEvents.SearchIncrementalUpdate, shoppingEvents.SearchEnd })
end
