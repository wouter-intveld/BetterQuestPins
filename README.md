# BetterQuestPins

World map pins for every quest your character can pick up right now, on the
World of Warcraft Forever client.

- A pin marks each quest giver: NPCs and objects such as wanted posters.
- Only quests you can take now: not done, not in your log, your race and
  class, prerequisites done, not gray, and at most 4 levels above you (a
  setting, from +0 to +10). Gray quests can be turned on in the settings.
- Holiday quests are off by default. Turn them on and only the holidays
  running today, read from the in-game calendar, get pins. World event
  quests are left out.
- Optional townsfolk pins, each type off until ticked. Only those your
  faction can use.
  - Services: flight masters, innkeepers, repair, bankers, mailboxes,
    auctioneers, stable masters, battlemasters, guild masters, tabard
    designers and spirit healers.
  - Trainers: class trainers (your class only), profession trainers, weapon
    masters, riding trainers and pet trainers (hunters only). "Only my
    professions" limits profession trainers to the skills you have.
  - Vendors: all vendors, or only those of ammo, food, drink, pet food,
    reagents, poisons, bags, potions or trade goods. Ammo, food and drink
    show for your level; pet food for what your pet eats (hunters only).
  - Rare mobs, with their level.

  With OpenMap, townsfolk are left to its own layer instead: BetterQuestPins
  hands it the NPC, object and item database and the mailboxes, so its map
  menu's Townsfolk section works without Questie (vendors, ammo, auctioneers,
  spirit healers and rare mobs too).
- Hover a pin to list its quests, coloured by difficulty. Click it to set a
  map waypoint.
- Pins update when you accept, turn in or abandon a quest, or level up.

Turn the pins off or make them smaller under Options > AddOns >
BetterQuestPins.

Pins appear on zone, continent and world maps. With
[OpenMap](https://www.curseforge.com/wow/addons/openmap), its stitched map
places them at every zoom, including in its combat and controller views.

## Commands

| Command | Action |
| --- | --- |
| `/bqp` | Open the settings |
| `/bqp town` | Open the townsfolk settings |
| `/bqp pins` | Turn quest pins on or off |
| `/bqp why <npcID>` | Explain why an NPC has a townsfolk pin or not |
| `/bqp perf` | Visible, registered and pooled icons; refresh and index build times |

## Requirements

[QuestieDB](https://www.curseforge.com/wow/addons/questiedb) provides the
quest and quest giver data. BetterQuestPins reads it at runtime and ships
none of it.

Release packages include the map libraries. To run directly from a Git
checkout, copy `LibStub`, `CallbackHandler-1.0`, and the two HereBeDragons 2.0
Lua files from TomTom's `libs/` into the paths listed at the top of
`BetterQuestPins.toc`. The local `libs/` directory is ignored by Git.

## Credits

The quest data comes from
[QuestieDB](https://www.curseforge.com/wow/addons/questiedb) by Lawgon and
TheCrux_BB. Its data started out in
[Questie](https://github.com/Questie/Questie) and was gathered over the years by
Muehe, Drejjmit, Dyaxler, Cheeq, TechnoHunter, Yttrium and more than a hundred
other contributors. Every pin on your map is their work. If BetterQuestPins
helps you, please thank them and support QuestieDB and Questie.

## License

BetterQuestPins is licensed under the GNU GPL v3 or later (see LICENSE). Its
quest blacklist, `Blacklist.lua`, is generated from Questie's own blacklist by
`tools/gen-blacklist.lua` and is used under the GPLv3, as Questie's license
allows.

The trainer tables, `Trainers.lua`, are generated the same way from Questie's
trainer lists by `tools/gen-trainers.lua`, also under the GPLv3. The item
lists of the vendor types in `BetterQuestPins.lua` come from Questie too. The mailbox
list, `Mailboxes.lua`, comes from Questie's mailbox list through
`tools/gen-mailboxes.lua`, under the same terms.
