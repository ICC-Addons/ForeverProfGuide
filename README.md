# Forever Prof Guide

**Step-by-step 1–300 leveling guides for your professions, with a shopping list priced from your auction house.**

Pick a profession and the guide shows what to craft at each skill level and how many. It builds a shopping list of the materials you still need. If you have Auctioneer installed, it prices that list from your server's auction house, and where a step has more than one option, it picks whichever is cheapest right now.

Version 1.4.0 · Made for WoW Forever (interface 16001)

**Professions:** Leatherworking · Blacksmithing · Engineering · Alchemy · Tailoring · Enchanting · Cooking

---

## Installing

1. Unzip the file.
2. Copy the **`ForeverProfGuide`** folder into:
   ```
   World of Warcraft\_forever_\Interface\AddOns\
   ```
   It should end up as `...\Interface\AddOns\ForeverProfGuide\ForeverProfGuide.toc`.
3. Start the game (or type `/reload`), and check that **Forever Prof Guide** is ticked in the AddOns list.
4. Optional: install **Auctioneer** and do a scan at the auction house to get live prices.

---

## Using it

- **Pick a profession** from the icons down the left side of the window.
- **Pick a skill range** with the buttons along the top. **Auto** follows your current skill. You can pick several ranges, and the guide remembers them per profession.
- **The shopping list** shows each material with its icon, how many you need, how many you have in your bags and bank, how many to buy and what that costs. Things you already have move to the bottom and are marked done.
- **At the auction house,** the shopping list opens in a panel next to the auction house window and updates as you buy.
  - **Click an item** to search the auction house for it.
  - **Shift-click an item** to link it in chat, or into the auction house search box.
  - Hover an item to see its tooltip.
- **Steps** shows what to craft at each skill level. The step you're on is highlighted, and steps you're past are faded.

## Commands

| Command | What it does |
|---|---|
| `/fpg` | Open or close the guide |
| `/fpg tailoring` | Open the guide for a profession. The start of the name is enough, e.g. `/fpg tail` or `/fpg en` |
| `/fpg ah` | Turn the shopping list panel at the auction house on or off. The **List at auction house** button in the guide does the same. |

`/profguide` works too.

If the guide is open when you open a profession window, it switches to that profession.

---

## Good to know

- Without Auctioneer the guide still works, but prices show as *no data*.
- Leveling routes are based on the wow-professions.com WoW Forever guides.
