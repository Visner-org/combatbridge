# CombatBridge

A damage meter for WildStar. A small window shows damage, healing, damage taken, armor broken and your top skills, for
you and your group.

![The damage tab](docs/meter.png) ![The skills tab](docs/skills.png) ![The armor tab](docs/armor.png)

It's new, and has only been tried on the Bezgelor server so far. It's made for fan-run servers, so check that yours allows add-ons.

## Install

1. Download [CombatBridge-addon.zip](https://github.com/Visner-org/combatbridge/releases/latest/download/CombatBridge-addon.zip),
   or get it with the DRED add-on manager.
2. Unpack its `CombatBridge` folder into the game's `Addons` folder, so you get `Addons\CombatBridge\toc.xml`.
   - Windows: `%APPDATA%\NCSOFT\WildStar\Addons` (paste that in Explorer's address bar; make the folder if it isn't there).
   - Mac and Linux: the same folder inside the Wine prefix or bottle the game runs in, under
     `drive_c/users/<name>/AppData/Roaming/NCSOFT/WildStar/Addons`.
3. If the game is open, type `/reloadui`. Otherwise, start it. The meter is on the right of the screen.

## Use

- Drag the window to move it, drag an edge to resize it.
- The tabs show damage, your skills, healing, damage taken, and armor broken with interrupts.
- **Report** posts the open tab to chat. It asks before posting.
- **Menu** (or a right-click) locks the meter, resets its place, shows a test fight or hides it.
- `/cb` lists all commands. `/cb test` shows a made-up fight, so you can see it without fighting.

Something wrong? [Open an issue](https://github.com/Visner-org/combatbridge/issues).

## License

[GPL-3.0 or later](LICENSE), without any warranty. A fan project, not connected to or approved by NCSOFT.
