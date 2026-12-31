# The Spotify Contract

A World of Warcraft **Forever** addon that answers price checks in guild chat. A guildmate types `? [item]` in guild chat and gets a whisper back with that item's auction house price.

Prices come from two places: the full auction house data published by Blizzard (through the guild's price site), and the scans of every guild member running the addon. Guild members pass new prices to each other in the background, so nobody has to run anything outside the game.

## Usage

Type in **guild chat**, shift-clicking the item to link it or typing its full name:

| You type | You get |
|---|---|
| `? [Major Healing Potion]` | Your faction's auction house (Horde or Alliance) |
| `? PVP [Major Healing Potion]` | The neutral auction house (Booty Bay, Gadgetzan, Everlook) |
| `?` + the Alliance word + `[Major Healing Potion]` | The Alliance auction house. The word is `ALLIANCE_WORD` at the top of `TheSpotifyContract.lua` |
| `? major healing potion` | Same as linking it. Works with `pvp` and the Alliance word too |

The reply comes back as a whisper (or in guild chat, see the options below), one line per item:

```
[Major Healing Potion] | Horde: 3-day avg 27S 88C | Lowest 27S 84C (774 up) | Data is 5 minutes old.
```

- **3-day avg**: average of the daily price over today and the two days before.
- **Lowest**: the cheapest buyout in the latest scan, and how many are up.
- **Data is … old**: when that item was last scanned.

Linking several items in one message gets one reply line for each. Only messages that start with `?` and contain an item link or exactly an item's full name are answered, so normal chat is ignored.

Alliance prices and item names come from the price site's data file only: they aren't scanned or passed between members, so for members without the hourly feed the Alliance prices are as old as their download.

Type `/tsc` for status: items stored for each auction house, when the website prices were last updated, who scanned and when, whether you're syncing, how many send lanes are in use, and messages sent and received this session.

Type `/tsc config`, click the minimap button or use the AddOn compartment to open the options:

- **Guild questions:** answer `? [item]` in guild chat. On by default; turn it off to leave answering to other members.
- **Reply in guild chat:** post the answer to guild chat for everyone instead of whispering the asker. Off by default. Whispered questions are always answered by whisper. The game blocks addon posts while your guild's chat is linked to Discord; the addon then whispers the answers instead. Untick and tick the option to try guild chat again.
- **Whispered questions:** when on, anyone can whisper you `? [item]` and you answer directly. Off by default. The question and reply whispers are hidden from your chat.
- **Easter eggs:** `?Full Name` (no item link) gets a set reply instead of a price. Add, edit or remove names in the options window.
- **Show addon messages:** prints every addon message the addon sends or receives to your chat, for watching price sync. Off by default; busy during the hourly sync.

## Install

1. Download the zip from the [Releases](../../releases/latest) page. It comes with auction house prices built in (rebuilt every night). The addon starts from those prices and your guild's hourly updates refresh them as they change, so there's no long first sync.
2. Extract the `TheSpotifyContract` folder into `World of Warcraft/_forever_/Interface/AddOns/`.
3. Restart the game, and make sure **The Spotify Contract** is ticked in the AddOns list.

## Scanning

The addon reads scans from **Auctionator** or **Auctioneer**. You don't need either to answer questions with the guild's data, but you need one of them to add your own scans.

- **Auctionator:** turn on **Replicate mode** in Auctionator's settings and use **Full Scan**. Replicate mode downloads every listing, which gives the outlier-proof price. Without it, a Full Scan only gives each item's lowest price and quantity.
- **Auctioneer:** regular Auctioneer scans work as they are.
- **Neutral AH:** scan at a neutral auction house. With Auctionator, a scan counts toward whichever AH you're standing at when it finishes. With Auctioneer, the two houses are already separate.
- **Pacing:** leave at least 15 minutes between scans. The game limits how often the full download can run.

### How prices are worked out

The daily price is the **quantity-weighted median** of all listings: the unit price at which half of the items for sale are cheaper. So one item listed at 1c next to 727 listed at 5s 30c prices at 5s 30c. On days with no scan that includes every listing, the day's lowest price is used instead.

## Syncing

Data is shared quietly over addon messages, anywhere in the world. It pauses **in combat** and **inside dungeons, raids and battlegrounds**, and catches up afterwards.

- **Website prices:** one member's PC downloads the full auction house data from the price site every 10 minutes. When that member logs in or types `/reload`, their addon shares the prices that changed since last time with everyone online. About once an hour Blizzard publishes new data, and a few hundred to a few thousand prices change.
- **After a scan:** a member's own Auctioneer or Auctionator scan is shared with the guild the same way. The newest price for an item wins, wherever it came from.
- **Catch-up:** when you log in, or after a fight or a dungeon, you get what you missed, privately.
- **On a question:** the answering member first checks for newer data in that item's AH subcategory (for example Consumables › Food & Drink).
- **Speed:** price data goes out on up to three addon channels at once, about one message per channel per second, with each message packed to hold 15 to 20 prices. If the game reports that it's throttling the addon, it drops to fewer channels and resends what was refused, so nothing is lost. `/tsc` shows how many channels are in use.

### One answer per question

When several members run the addon, the asker still gets a single reply. Each member's addon waits a short random moment, then claims the question with a tiny guild addon message. The first claim wins and everyone else stays quiet. If two claims land at the same moment, the alphabetically lower character name answers. Members who aren't in combat wait less, so they usually answer first.

A second reply can only happen if guild addon messages lag by more than about 0.7 seconds, so one member doesn't see another's claim in time. That should be rare, and it means one extra line, not a flood.

## Known limits

- Forever's replicate download can be incomplete, so the "up" count can be lower than the real number.
- Website prices only reach the guild when the member running the downloader logs in or reloads. If they don't play for a while, the guild's prices age (`/tsc` shows how old they are).
- Any member running the addon can share data, including wrong prices. The median limits the damage from bad listings, but data isn't checked for where it came from.

## License

MIT, see [LICENSE](LICENSE).

Made by Jeff Wilton (in game: Joe Roegan, Horde).
