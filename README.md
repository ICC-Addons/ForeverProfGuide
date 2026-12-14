# Forever Prof Guide

**Step-by-step 1–300 leveling guides for your professions, with a shopping list priced from your auction house.**

Pick a profession and the guide shows what to craft at each skill level and how many. It builds a shopping list of the materials you still need. If you have **Auctioneer**, **Auctionator** or **TradeSkillMaster** installed, it prices that list from your server's auction house, and where a step has more than one option, it picks whichever is cheapest right now.

Version 1.7.0 · Made for WoW Forever (interface 16001)

**Crafting guides:** Leatherworking · Blacksmithing · Engineering · Alchemy · Tailoring · Enchanting · Cooking · First Aid

**Where-to-gather guides:** Mining · Herbalism · Skinning

---

## Installing

1. Unzip the file.
2. Copy the **`ForeverProfGuide`** folder into:
   ```
   World of Warcraft\_forever_\Interface\AddOns\
   ```
   It should end up as `...\Interface\AddOns\ForeverProfGuide\ForeverProfGuide.toc`.
3. Start the game (or type `/reload`), and check that **Forever Prof Guide** is ticked in the AddOns list.
4. Optional: install **Auctioneer**, **Auctionator** or **TradeSkillMaster** and do a scan at the auction house to get live prices.

---

## Using it

- **Pick a profession** from the icons down the left side of the window.
- **Pick a skill range** with the buttons along the top. **Auto** follows your current skill. You can pick several ranges, and the guide remembers them per profession.
- **The shopping list** shows each material with its icon, how many you need, how many you have in your bags and bank, how many to buy and what that costs. Things you already have move to the bottom and are marked done.
- **Cheaper to make:** if crafting a material yourself (bolts of cloth, smelted bars, leather) costs less than buying it, the shopping list says **make it** and how much you'd save. Hover it to see what it takes and whether you have the skill.
- **At the auction house,** the shopping list opens in a panel next to the auction house window and updates as you buy.
  - **Buy mode:** the bar at the top shows the next thing to buy. Click it to search for it, and use the arrows to step through the list. Once you've bought enough of something, the next item moves up.
  - **Click an item** to search the auction house for it.
  - **Shift-click an item** to link it in chat, or into the auction house search box.
  - Hover an item to see its tooltip.
- **Training and recipes** lists the profession ranks (Journeyman, Expert, Artisan) and every recipe you still need for the skill range, with where to get each one and what it costs. The header total includes them. Rank prices start at the standard trainer prices. Recipe prices are filled in the first time you open the trainer or vendor that sells them, and are remembered for all your characters. Recipes you already know are left out once you've opened your profession window.
- **Steps** shows what to craft at each skill level. The step you're on is highlighted with how many crafts you've done, and steps you've finished are ticked and faded.
- **Crafting tracker:** when you open your profession window, a small panel next to it shows what to make right now, how many are left, your materials (in your bags), and a **+1** each time you skill up. The **Tracker** button in the guide turns it on or off.
- **Gathering professions** show which zones to go to for each skill range, plus trainer tips.

## Commands

| Command | What it does |
|---|---|
| `/fpg` | Open or close the guide |
| `/fpg tailoring` | Open the guide for a profession. The start of the name is enough, e.g. `/fpg tail` or `/fpg en` |
| `/fpg prices` | Show which auction addons are loaded. `/fpg prices auctionator` (or `auctioneer`, `tsm`) uses only that one; `/fpg prices auto` goes back to using all of them. |
| `/fpg tracker` | Turn the crafting tracker next to the profession window on or off. The **Tracker** button in the guide does the same. |
| `/fpg ah` | Turn the shopping list panel at the auction house on or off. The **At auction house** button in the guide does the same. |

`/profguide` works too.

If the guide is open when you open a profession window, it switches to that profession.

---

## Good to know

- **Prices** come from whichever auction addon you have:
  - **Auctioneer** gives the most accurate totals: it adds up the cheapest actual listings, so buying 40 of something counts the pricier ones too.
  - **Auctionator** and **TradeSkillMaster** give one price per item (the lowest buyout from your last scan), times how many you need.
  - With more than one installed, each item uses Auctioneer first, then Auctionator, then TSM. The line under the cost in the guide's header says which were used. Click it to pick just one, or use `/fpg prices`.
- Without any auction addon the guide still works, but prices show as *no data*.
- Leveling routes are based on the wow-professions.com WoW Forever guides.
