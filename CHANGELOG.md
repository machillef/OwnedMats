# Changelog

## [1.2.3] - 2026-12-12

### Changed
- **Best Crafts** reuses bag counts and material prices within each scan. Switching between Have Mats, Ready Only and All Recipes now filters the existing results immediately.

### Fixed
- **Scan AH** shows its progress (item X / Y) in the Best Crafts footer. Progress stays visible while prices update, and each progress update redraws only the footer.
- **Ready Only** checks for enchanting vellum in both the list and live searches. Switching filters picks up pending bag changes immediately.
- **Not Learned** can search for recipe items by name even when the game has no reagent data for any matching recipe.
- Best Crafts explains when the profit filter hides all matches, keeps tooltip ages in sync with prices and confirms searches when Auctionator cannot report progress.

## [1.2.2] - 2026-12-05

### Fixed
- Reagents with a cached vendor price now use the cheaper of the vendor and AH price. A 50g vendor price for Arcane Crystal hid its ~15g AH price and made Transmute: Arcanite look like a loss.

## [1.2.1] - 2026-11-23

### Changed
- Renamed to **Owned Mats** (addon folder `OwnedMats`), since CurseForge does not allow "Auctionator" in another project's name. Settings saved under the old name are not carried over.

## [1.2.0] - 2026-11-21

First public release.

### Added
- **Not Learned** tab in the Best Crafts window: unlearned recipes of the open profession with Recipe Cost, Profit/Craft and Payback (crafts needed to earn back the recipe price).
- **Scan AH** in the Not Learned tab also searches for the recipe items.

### Fixed
- Recipes with an unknown cost or payback stay at the bottom of the list in both sort directions.

## [1.1.1]

### Fixed
- The **Best Crafts** button stays visible when a UI skin addon restyles the Professions window.

## [1.1.0]

### Added
- Price of missing mats and Cash Profit lines in the Professions window.
- Best Crafts window (`/aom list`) with filters, sortable columns, tooltips and a live **Scan AH** button.
