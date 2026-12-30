# CombatBridge

A damage and threat meter for WildStar. Damage, healing, threat and more, in small windows you put where you like.
It all stays in the game.

![A threat window snapped above a damage window](docs/windows.png) ![The gear menu over the threat and skills windows](docs/menu.png)

It's new and has only been tried on the Bezgelor server. Group features haven't had much testing yet. It's made for
fan-run servers, so check that yours allows add-ons.

## What you get

- **Damage, healing and damage taken** for you and your group. Click a name to see their skills.
- **Threat.** Every enemy fighting you or your group, who it's attacking, and your threat on your target.
  The window flashes red when an enemy turns from someone else to you.
- **My skills**, and **armor broken** with interrupts.
- **Past fights.** Go back through your last 8.
- **Death recap.** The last hits before you died.
- **Up to 6 windows**, each showing something different. They snap together.
- **Out of your way.** Fade out of combat, see-through backgrounds, and a lock.

## Install

1. Download [CombatBridge-addon.zip](https://github.com/Visner-org/combatbridge/releases/latest/download/CombatBridge-addon.zip),
   or get it with the DRED add-on manager.
2. Unpack its `CombatBridge` folder into the game's `Addons` folder, so you get `Addons\CombatBridge\toc.xml`.
   - Windows: `%APPDATA%\NCSOFT\WildStar\Addons` (paste that in Explorer's address bar. Make the folder if it isn't there).
   - Mac and Linux: the same folder inside the Wine prefix or bottle the game runs in, under
     `drive_c/users/<name>/AppData/Roaming/NCSOFT/WildStar/Addons`.
3. If the game is open, type `/reloadui`. Otherwise, start it. The meter is on the right of the screen.

## The window

Drag the top or bottom to move it. Drag an edge to resize it. The buttons at the top:

- **Padlock** locks the window where it is.
- **Gear** picks what the window shows. It also has past fights, **Fit 5 bars**, new window, close window and
  more options. A right-click does the same outside combat.
- **X** starts a new fight. The old one is kept in past fights.
- **Speaker** posts what the window shows to guild chat, group chat or players nearby. It asks before posting.

## Commands

- `/cb` lists them all.
- `/cb window` opens another window. `/cb undo` brings back one you closed.
- `/cb test` shows a made-up fight, so you can look around without fighting.

## Good to know

- The game only sends threat numbers for your target, so the other enemies show who they're on but no percentage.
- Past fights are forgotten when you log out or `/reloadui`. Your windows and settings are kept.

Something wrong? [Open an issue](https://github.com/Visner-org/combatbridge/issues).

## License

[GPL-3.0 or later](LICENSE), without any warranty. A fan project, not connected to or approved by NCSOFT.
