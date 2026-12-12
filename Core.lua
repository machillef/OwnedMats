local ADDON_NAME, ns = ...
local CALLER_ID = "OwnedMats"

ns.CALLER_ID = CALLER_ID
ns.LABEL_COLOR = "|cff66d9ef"
ns.COST_COLOR = "|cffffb84d"
ns.COLOR_END = "|r"

local initialized = false
local displayFrame = nil
local bestCraftsButton = nil
local hookedAucFrame = false

function ns.GetDB()
  if type(OwnedMatsDB) ~= "table" then
    OwnedMatsDB = {}
  end
  if OwnedMatsDB.enabled == nil then
    OwnedMatsDB.enabled = true
  end
  if OwnedMatsDB.filterMode == nil then
    OwnedMatsDB.filterMode = "have" -- "have", "ready", "all", "unlearned"
  end
  if type(OwnedMatsDB.recipeItems) ~= "table" then
    OwnedMatsDB.recipeItems = {} -- recipeID -> itemID of the item that teaches it
  end
  if OwnedMatsDB.onlyTrueProfit == nil then
    OwnedMatsDB.onlyTrueProfit = false
  end
  if OwnedMatsDB.sortKey == nil then
    OwnedMatsDB.sortKey = "cashProfit"
  end
  if OwnedMatsDB.sortDesc == nil then
    OwnedMatsDB.sortDesc = true
  end
  return OwnedMatsDB
end

function ns.GetBagCount(itemID)
  if type(itemID) ~= "number" then
    return 0
  end
  if C_Item and C_Item.GetItemCount then
    -- Bags only: includeBank=false, includeUses=false, includeReagentBank=false, includeAccountBank=false
    return C_Item.GetItemCount(itemID, false, false, false, false) or 0
  elseif GetItemCount then
    return GetItemCount(itemID, false, false, false) or 0
  end
  return 0
end

function ns.GetUnitPrice(itemID)
  if not (Auctionator and Auctionator.API and Auctionator.API.v1) then
    return 0
  end
  local vendorPrice = Auctionator.API.v1.GetVendorPriceByItemID(CALLER_ID, itemID)
  local auctionPrice = Auctionator.API.v1.GetAuctionPriceByItemID(CALLER_ID, itemID)

  -- Cheaper source wins: a cached vendor price (e.g. a 50g Arcane Crystal) must not
  -- hide a cheaper AH listing
  if vendorPrice and auctionPrice then
    return math.min(vendorPrice, auctionPrice)
  end
  return vendorPrice or auctionPrice or 0
end

function ns.IsBasicReagentSlot(slot)
  if Enum and Enum.CraftingReagentType and Enum.CraftingReagentType.Basic ~= nil then
    return slot.reagentType == Enum.CraftingReagentType.Basic
  end
  return slot.required ~= false
end

-- Each recipe starts with the same bag contents. Only its own slots compete for them.
local function TakeFromBags(remaining, getBagCount, itemID, needed)
  local have = remaining[itemID] or getBagCount(itemID)
  local used = math.min(have, needed)
  remaining[itemID] = have - used
  return used
end

local function AddCost(cost, itemID, needed, used, price)
  cost.totalUnits = cost.totalUnits + needed
  cost.ownedUnits = cost.ownedUnits + used
  if not cost.breakdown then
    return
  end
  local missing = needed - used
  cost.fullCost = cost.fullCost + needed * price
  cost.missingCost = cost.missingCost + missing * price
  if price == 0 then
    cost.hasUnknownFullPrice = true
    if missing > 0 then
      cost.hasUnknownMissingPrice = true
    end
  end
  if itemID then
    table.insert(cost.breakdown, {
      itemID = itemID, needed = needed, usedFromBags = used, missing = missing, unitPrice = price,
    })
  end
end

-- Live search filters supply only GetBagCount. No prices or breakdown are
-- needed to decide whether a recipe matches the current inventory.
function ns.CalculateCosts(schematic, transaction, items, isScroll)
  items = items or ns
  local remaining = {}
  local cost = {
    fullCost = 0, missingCost = 0, totalUnits = 0, ownedUnits = 0,
    hasUnknownMissingPrice = false, hasUnknownFullPrice = false,
    breakdown = items.GetUnitPrice and {},
  }

  for index, slot in ipairs(schematic.reagentSlotSchematics or {}) do
    local reagents = slot.reagents
    if reagents and #reagents > 0 then
      local needed = slot.quantityRequired or 0
      local allocations = transaction and transaction:GetAllocations(index)
      if allocations then
        for _, reagent in ipairs(reagents) do
          local id = reagent.itemID
          local allocation = id and allocations:FindAllocationByReagent(reagent)
          local qty = allocation and allocation:GetQuantity() or 0
          if qty > 0 then
            local used = TakeFromBags(remaining, items.GetBagCount, id, qty)
            AddCost(cost, id, qty, used, items.GetUnitPrice and items.GetUnitPrice(id))
          end
        end
        needed = needed - allocations:Accumulate()
      end

      if needed > 0 and ns.IsBasicReagentSlot(slot) then
        -- Use any owned quality in slot order, but buy at the cheapest known price.
        local used, cheapest, chosen = 0, 0, nil
        for _, reagent in ipairs(reagents) do
          local id = reagent.itemID
          if id then
            if used < needed then
              used = used + TakeFromBags(remaining, items.GetBagCount, id, needed - used)
            end
            if items.GetUnitPrice then
              local price = items.GetUnitPrice(id)
              chosen = chosen or id
              if price > 0 and (cheapest == 0 or price < cheapest) then
                cheapest, chosen = price, id
              end
            end
          end
        end
        AddCost(cost, chosen, needed, used, cheapest)
      end
    end
  end
  -- Vellum is required for a scroll even when its vendor price is unknown.
  local vellum = isScroll and Auctionator.Constants and Auctionator.Constants.EnchantingVellumID
  cost.missingVellum = vellum and items.GetBagCount(vellum) < 1
  cost.hasAnyMat = cost.ownedUnits > 0
  cost.isReady = cost.hasAnyMat and cost.ownedUnits >= cost.totalUnits and not cost.missingVellum
  return cost
end

local function GetItemIDByReagentQuality(possibleItemIDs, wantedQuality, allQualities)
  if #possibleItemIDs == 1 then
    return possibleItemIDs[1]
  end
  if not (allQualities and C_TradeSkillUI.GetItemReagentQualityByItemInfo) then
    return possibleItemIDs[1]
  end
  for _, itemID in ipairs(possibleItemIDs) do
    local quality = C_TradeSkillUI.GetItemReagentQualityByItemInfo(itemID)
    if allQualities[quality] == wantedQuality then
      return itemID
    end
  end
  return possibleItemIDs[1]
end

-- Prefer the exact output link for a selected quality. Enchant scrolls are
-- identified by Auctionator's spell map rather than the schematic output.
function ns.GetRecipeOutput(info, schematic, transaction)
  local T = C_TradeSkillUI
  local id = info.recipeID
  local operation, reagents, guid
  if transaction and (not info.isEnchantingRecipe or schematic.hasCraftingOperationInfo) then
    reagents = transaction:CreateCraftingReagentInfoTbl()
    guid = transaction:GetAllocationItemGUID()
    if T.GetCraftingOperationInfo then
      local ok, result = pcall(T.GetCraftingOperationInfo, id, reagents, guid, transaction:IsApplyingConcentration())
      if ok then
        operation = result
      end
    end
  end

  if info.isEnchantingRecipe then
    local map = Auctionator.CraftingInfo and Auctionator.CraftingInfo.EnchantSpellsToItems
    local outputs = map and map[id]
    if outputs and operation and T.GetQualitiesForRecipe then
      return GetItemIDByReagentQuality(outputs, operation.guaranteedCraftingQualityID, T.GetQualitiesForRecipe(id))
    end
    return outputs and outputs[1]
  end

  local quality = operation and info.qualityIDs and info.qualityIDs[operation.craftingQuality]
  local outputs = T.GetRecipeQualityItemIDs and T.GetRecipeQualityItemIDs(id)
  if (not outputs or #outputs == 1) and T.GetRecipeOutputItemData then
    local ok, data
    if transaction then
      ok, data = pcall(T.GetRecipeOutputItemData, id, reagents, guid, quality)
    else
      ok, data = pcall(T.GetRecipeOutputItemData, id)
    end
    if ok and data and data.hyperlink then
      return data.hyperlink
    end
  elseif outputs and quality and T.GetQualitiesForRecipe then
    local qualities = T.GetQualitiesForRecipe(id)
    local index = qualities and tIndexOf(qualities, quality)
    if index and outputs[index] then
      local _, link = C_Item.GetItemInfo(outputs[index])
      return link or schematic.outputItemID
    end
  end
  return schematic.outputItemID
end

function ns.GetPriceAge(output)
  local api = Auctionator.API.v1
  local read = type(output) == "string" and api.GetAuctionAgeByItemLink or api.GetAuctionAgeByItemID
  return read(CALLER_ID, output)
end

-- The scanner supplies per-pass lookups and only lists priced outputs. The
-- selected recipe still needs a material cost when its output has no price.
function ns.EvaluateRecipe(info, schematic, transaction, items)
  local api = Auctionator.API.v1
  local output = ns.GetRecipeOutput(info, schematic, transaction)
  local price
  if output then
    local read = type(output) == "string" and api.GetAuctionPriceByItemLink or api.GetAuctionPriceByItemID
    price = read(CALLER_ID, output) or 0
  end
  if items and (not price or price <= 0) then
    return
  end

  local cost = ns.CalculateCosts(schematic, transaction, items, info.isEnchantingRecipe and output ~= nil)
  cost.output = output
  cost.ahPrice = price
  cost.outputCount = schematic.quantityMin or 1

  local vellum = Auctionator.Constants and Auctionator.Constants.EnchantingVellumID
  if info.isEnchantingRecipe and output and vellum then
    local vendor = items and items.vellumPrice or api.GetVendorPriceByItemID(CALLER_ID, vellum) or 0
    if items then
      items.vellumPrice = vendor
    end
    if vendor > 0 then
      cost.fullCost = cost.fullCost + vendor
      if cost.missingVellum then
        cost.missingCost = cost.missingCost + vendor
      end
    end
  end
  return cost
end

function ns.CalculateProfit(currentAH, toCraft, count)
  local afterCut = (Auctionator.Constants and Auctionator.Constants.AfterAHCut) or 0.95
  local raw = currentAH * count * afterCut - toCraft
  if Auctionator.Constants and Auctionator.Constants.IsForever then
    return math.floor(raw + 0.5)
  end
  return math.floor(math.floor(raw) / 100) * 100
end

function ns.FormatMoney(amount)
  return GetMoneyString(math.max(0, math.floor(amount + 0.5)), true)
end

function ns.FormatSignedMoney(amount, positiveColor)
  local posColor = positiveColor or GREEN_FONT_COLOR
  if amount >= 0 then
    return posColor:WrapTextInColorCode(ns.FormatMoney(amount))
  else
    return RED_FONT_COLOR:WrapTextInColorCode("-" .. ns.FormatMoney(-amount))
  end
end

local function AnchorDisplayFrame(schematicForm)
  displayFrame:ClearAllPoints()

  local aucFrame = AuctionatorCraftingInfoProfessionsFrame
  if aucFrame and aucFrame:IsShown() and aucFrame.Total then
    displayFrame:SetPoint("TOPLEFT", aucFrame.Total, "BOTTOMLEFT", 0, -4)
    return
  end

  local reagents = schematicForm.Reagents
  if not reagents then
    return
  end

  local lowest = reagents
  local candidates = { schematicForm.OptionalReagents }
  if schematicForm.extraSlotFrames then
    for _, f in ipairs(schematicForm.extraSlotFrames) do
      table.insert(candidates, f)
    end
  end
  for _, f in ipairs(candidates) do
    if f and f:IsShown() and f:GetBottom() and lowest:GetBottom() and f:GetBottom() < lowest:GetBottom() then
      lowest = f
    end
  end

  displayFrame:SetPoint("LEFT", reagents, "LEFT", 0, -10)
  displayFrame:SetPoint("TOP", lowest, "BOTTOM", 0, -5)
end

function ns.UpdateDisplay()
  if not displayFrame or not ProfessionsFrame or not ProfessionsFrame.CraftingPage then
    return
  end

  local schematicForm = ProfessionsFrame.CraftingPage.SchematicForm
  if not schematicForm or not schematicForm:IsVisible() then
    displayFrame:Hide()
    return
  end

  if not ns.GetDB().enabled then
    displayFrame:Hide()
    return
  end

  if Auctionator.Config and Auctionator.Config.Options and Auctionator.Config.Options.CRAFTING_INFO_SHOW then
    if not Auctionator.Config.Get(Auctionator.Config.Options.CRAFTING_INFO_SHOW) then
      displayFrame:Hide()
      return
    end
  end

  local recipeInfo = schematicForm:GetRecipeInfo()
  if not recipeInfo or not recipeInfo.recipeID then
    displayFrame:Hide()
    return
  end

  local recipeLevel = schematicForm.GetCurrentRecipeLevel and schematicForm:GetCurrentRecipeLevel() or nil
  local recipeSchematic = C_TradeSkillUI.GetRecipeSchematic(recipeInfo.recipeID, false, recipeLevel)
  if not recipeSchematic or not recipeSchematic.reagentSlotSchematics or #recipeSchematic.reagentSlotSchematics == 0 then
    displayFrame:Hide()
    return
  end

  local transaction = schematicForm.GetTransaction and schematicForm:GetTransaction() or nil
  local cost = ns.EvaluateRecipe(recipeInfo, recipeSchematic, transaction)

  local lines = {}
  local showCost = true
  local showProfit = true
  if Auctionator.Config and Auctionator.Config.Options then
    if Auctionator.Config.Options.CRAFTING_INFO_SHOW_COST then
      showCost = Auctionator.Config.Get(Auctionator.Config.Options.CRAFTING_INFO_SHOW_COST)
    end
    if Auctionator.Config.Options.CRAFTING_INFO_SHOW_PROFIT then
      showProfit = Auctionator.Config.Get(Auctionator.Config.Options.CRAFTING_INFO_SHOW_PROFIT)
    end
  end

  if showCost then
    local costText
    if cost.hasUnknownMissingPrice then
      if cost.missingCost == 0 then
        costText = ns.COST_COLOR .. "Unavailable (unpriced mat)" .. ns.COLOR_END
      else
        costText = ns.COST_COLOR .. ns.FormatMoney(cost.missingCost) .. " (+ unpriced)" .. ns.COLOR_END
      end
    elseif cost.isReady then
      costText = GREEN_FONT_COLOR:WrapTextInColorCode(ns.FormatMoney(0) .. " (All in bags)")
    else
      costText = ns.COST_COLOR .. ns.FormatMoney(cost.missingCost) .. ns.COLOR_END
    end
    table.insert(lines, ns.LABEL_COLOR .. "Price of missing mats:" .. ns.COLOR_END .. " " .. costText)
  end

  if showProfit and cost.ahPrice ~= nil then
    if cost.ahPrice == 0 then
      table.insert(lines, ns.LABEL_COLOR .. "Cash Profit:" .. ns.COLOR_END .. " " .. ns.COST_COLOR .. "Auction price unavailable" .. ns.COLOR_END)
    elseif cost.hasUnknownMissingPrice then
      table.insert(lines, ns.LABEL_COLOR .. "Cash Profit:" .. ns.COLOR_END .. " " .. ns.COST_COLOR .. "Incomplete (unpriced mat)" .. ns.COLOR_END)
    else
      local count = (schematicForm.recipeSchematic and schematicForm.recipeSchematic.quantityMin) or cost.outputCount
      local profit = ns.CalculateProfit(cost.ahPrice, cost.missingCost, count)
      local profitText = ns.FormatSignedMoney(profit, GREEN_FONT_COLOR)

      local warning = ""
      if Auctionator.CraftingInfo and Auctionator.CraftingInfo.GetProfitWarning then
        local api = Auctionator.API.v1
        local isExact = type(cost.output) == "string" and api.IsAuctionDataExactByItemLink or api.IsAuctionDataExactByItemID
        local exact = isExact(CALLER_ID, cost.output)
        warning = Auctionator.CraftingInfo.GetProfitWarning(profit, ns.GetPriceAge(cost.output), true, exact) or ""
      end

      table.insert(lines, ns.LABEL_COLOR .. "Cash Profit:" .. ns.COLOR_END .. " " .. profitText .. warning)
    end
  end

  if #lines == 0 then
    displayFrame:Hide()
    return
  end

  AnchorDisplayFrame(schematicForm)
  displayFrame.Text:SetText(table.concat(lines, "\n"))
  displayFrame:SetHeight(16 * #lines)
  displayFrame:Show()
end

local function HookAuctionatorFrameIfPresent()
  if hookedAucFrame then
    return
  end
  if AuctionatorCraftingInfoProfessionsFrame then
    hookedAucFrame = true
    hooksecurefunc(AuctionatorCraftingInfoProfessionsFrame, "UpdateTotal", ns.UpdateDisplay)
    hooksecurefunc(AuctionatorCraftingInfoProfessionsFrame, "ShowIfRelevant", ns.UpdateDisplay)
  end
end

function ns.RefreshAll()
  ns.UpdateDisplay()
  ns.ScheduleScannerRefresh()
end

local function InitializeProfessionsUI()
  if not (ProfessionsFrame and ProfessionsFrame.CraftingPage and ProfessionsFrame.CraftingPage.SchematicForm) then
    return
  end

  HookAuctionatorFrameIfPresent()

  if initialized then
    ns.RefreshAll()
    return
  end
  initialized = true

  local schematicForm = ProfessionsFrame.CraftingPage.SchematicForm

  displayFrame = CreateFrame("Frame", "OwnedMatsProfessionsFrame", schematicForm)
  displayFrame:SetSize(320, 32)
  displayFrame:SetFrameLevel(520)

  local text = displayFrame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  text:SetJustifyH("LEFT")
  text:SetSpacing(1.5)
  text:SetPoint("TOPLEFT", displayFrame, "TOPLEFT", 0, 0)
  displayFrame.Text = text

  -- "Best Crafts" button in the top-right header bar of ProfessionsFrame
  bestCraftsButton = CreateFrame("Button", "OwnedMatsBestCraftsButton", ProfessionsFrame, "UIPanelButtonTemplate")
  bestCraftsButton:SetSize(96, 20)
  bestCraftsButton:SetText("Best Crafts")
  bestCraftsButton:SetPoint("TOPRIGHT", ProfessionsFrame, "TOPRIGHT", -32, -3)
  -- DIALOG strata: UI skins draw their title bars above a plain child button and hide it
  bestCraftsButton:SetFrameStrata("DIALOG")
  bestCraftsButton:SetScript("OnClick", function()
    if ns.ToggleScannerWindow then
      ns.ToggleScannerWindow()
    end
  end)
  bestCraftsButton:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_BOTTOMLEFT")
    GameTooltip:SetText("Owned Mats", 0.4, 0.85, 0.94)
    GameTooltip:AddLine("Scan all learned recipes in this profession and sort by Cash Profit using materials in your bags.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  bestCraftsButton:SetScript("OnLeave", function()
    GameTooltip:Hide()
  end)

  ProfessionsFrame:HookScript("OnShow", function()
    bestCraftsButton:SetAlpha(1)
    bestCraftsButton:Show()
  end)

  ProfessionsFrame:HookScript("OnHide", function()
    if ns.HideScannerWindow then
      ns.HideScannerWindow()
    end
  end)

  hooksecurefunc(schematicForm, "Init", function()
    HookAuctionatorFrameIfPresent()
    ns.UpdateDisplay()
  end)

  if schematicForm.statsChangedHandler then
    hooksecurefunc(schematicForm, "statsChangedHandler", ns.UpdateDisplay)
  end

  if ProfessionsRecipeSchematicFormMixin and ProfessionsRecipeSchematicFormMixin.Event then
    if ProfessionsRecipeSchematicFormMixin.Event.AllocationsModified then
      schematicForm:RegisterCallback(ProfessionsRecipeSchematicFormMixin.Event.AllocationsModified, ns.UpdateDisplay)
    end
    if ProfessionsRecipeSchematicFormMixin.Event.UseBestQualityModified then
      schematicForm:RegisterCallback(ProfessionsRecipeSchematicFormMixin.Event.UseBestQualityModified, ns.UpdateDisplay)
    end
  end

  if Auctionator and Auctionator.API and Auctionator.API.v1 and Auctionator.API.v1.RegisterForDBUpdate then
    Auctionator.API.v1.RegisterForDBUpdate(CALLER_ID, ns.RefreshAll)
  end

  ns.RefreshAll()
end

local eventFrame = CreateFrame("Frame")
eventFrame:RegisterEvent("PLAYER_LOGIN")
eventFrame:RegisterEvent("TRADE_SKILL_SHOW")
eventFrame:RegisterEvent("TRADE_SKILL_DATA_SOURCE_CHANGED")
eventFrame:RegisterEvent("BAG_UPDATE_DELAYED")
eventFrame:RegisterEvent("PLAYER_INTERACTION_MANAGER_FRAME_SHOW")
eventFrame:RegisterEvent("PLAYER_INTERACTION_MANAGER_FRAME_HIDE")
eventFrame:SetScript("OnEvent", function(_, event, arg1)
  if event == "PLAYER_LOGIN" then
    ns.GetDB()
    if Auctionator and Auctionator.CraftingInfo and Auctionator.CraftingInfo.InitializeProfessionsFrame then
      hooksecurefunc(Auctionator.CraftingInfo, "InitializeProfessionsFrame", function()
        HookAuctionatorFrameIfPresent()
        InitializeProfessionsUI()
      end)
    end
    if ProfessionsFrame then
      InitializeProfessionsUI()
    end
  elseif event == "TRADE_SKILL_SHOW" or event == "TRADE_SKILL_DATA_SOURCE_CHANGED" then
    InitializeProfessionsUI()
    C_Timer.After(0, function()
      HookAuctionatorFrameIfPresent()
      ns.RefreshAll()
    end)
  elseif event == "BAG_UPDATE_DELAYED" then
    if initialized and ProfessionsFrame and ProfessionsFrame:IsVisible() then
      ns.RefreshAll()
    end
  elseif event == "PLAYER_INTERACTION_MANAGER_FRAME_SHOW" or event == "PLAYER_INTERACTION_MANAGER_FRAME_HIDE" then
    if arg1 == Enum.PlayerInteractionType.Auctioneer and ns.UpdateScannerAHState then
      C_Timer.After(0, ns.UpdateScannerAHState)
    end
  end
end)

SLASH_OWNEDMATS1 = "/aom"
SLASH_OWNEDMATS2 = "/ownedmats"
SlashCmdList["OWNEDMATS"] = function(msg)
  local cmd = (msg or ""):lower():match("^%s*(.-)%s*$")
  local db = ns.GetDB()

  if cmd == "list" or cmd == "scan" or cmd == "best" then
    if ns.ToggleScannerWindow then
      ns.ToggleScannerWindow()
    end
    return
  end

  if cmd == "toggle" or cmd == "on" or cmd == "off" then
    if cmd == "on" then
      db.enabled = true
    elseif cmd == "off" then
      db.enabled = false
    else
      db.enabled = not db.enabled
    end
    print("|cff66d9efOwnedMats:|r " .. (db.enabled and "Enabled" or "Disabled"))
    ns.UpdateDisplay()
    return
  end

  if cmd == "debug" then
    if not (ProfessionsFrame and ProfessionsFrame.CraftingPage and ProfessionsFrame.CraftingPage.SchematicForm) then
      print("|cff66d9efOwnedMats:|r Open a profession window first.")
      return
    end
    local schematicForm = ProfessionsFrame.CraftingPage.SchematicForm
    local recipeInfo = schematicForm:GetRecipeInfo()
    if not recipeInfo then
      print("|cff66d9efOwnedMats:|r Select a recipe first.")
      return
    end
    local recipeLevel = schematicForm.GetCurrentRecipeLevel and schematicForm:GetCurrentRecipeLevel() or nil
    local recipeSchematic = C_TradeSkillUI.GetRecipeSchematic(recipeInfo.recipeID, false, recipeLevel)
    local transaction = schematicForm.GetTransaction and schematicForm:GetTransaction() or nil
    local cost = ns.CalculateCosts(recipeSchematic, transaction)
    print(string.format("|cff66d9efOwnedMats:|r %s (Full: %s, Missing: %s)", recipeInfo.name or "?", ns.FormatMoney(cost.fullCost), ns.FormatMoney(cost.missingCost)))
    for _, entry in ipairs(cost.breakdown) do
      local itemName = (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(entry.itemID)) or tostring(entry.itemID)
      print(string.format("  - %s: need %d, in bags %d, missing %d @ %s", itemName, entry.needed, entry.usedFromBags, entry.missing, ns.FormatMoney(entry.unitPrice)))
    end
    return
  end

  print("|cff66d9efOwnedMats:|r Commands: /aom list | /aom toggle | /aom on | /aom off | /aom debug")
end
