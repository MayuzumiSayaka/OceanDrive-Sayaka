Ocean Drive by SpaYco
=====================

Launcher and compatibility runtime maintained by SpaYco.
See Credits in the launcher or CREDITS.txt for all upstream contributors.

A compatibility layer that runs one Xbox Series title on Windows.
No game files are included, and none will be: bring your own copy.

What you need
-------------
- Your own copy of the title (its folder with the .exe).
- Windows 10 (supported Agility SDK build) or Windows 11, 64-bit, with a
  DirectX 12 graphics card and current drivers. Keep the bundled D3D12 folder.
- 32 GB of RAM (the tested run has 27 GB committed: keep the page file on), an
  SSD for the title's files.
- 12 GB of video memory for the Series X profile at 1440p. Less: choose the
  Series S profile ("1080p class").
- DLSS / Frame Generation: the required NVIDIA runtime is bundled in
  streamline/bin/x64. Keep that folder beside OceanDrive.exe. Its components
  are separately licensed; their notices are included in streamline/.

Release defaults: 1080p, DLSS Balanced, Frame Generation on, fullscreen.
These match the maintainer's current settings; availability depends on GPU.

Tested on one PC only: RTX 4070 SUPER 12 GB, Ryzen 7 7800X3D, 32 GB RAM,
Windows 11, 1440p, Series X profile, DLSS Quality.

Start
-----
1. Unpack the .zip anywhere. Keep OceanDrive.exe and victory.exe together.
2. Start OceanDrive.exe. Windows may warn about an unknown publisher (the
   programs are not signed): "More info" > "Run anyway". You can build both
   programs yourself from the source instead (see the repository's README).
3. First start: choose the folder that holds your copy of the title. This is
   asked once. A shortcut "Ocean Drive" is put on the desktop.
   "Cache folder" (optional): where the translated shaders and compiled
   pipelines are kept (several GB). The default is on drive C:; choose a
   folder on another drive if C: is short of room. They are made again
   there on the next start.
4. Choose your settings and press Play.
   "Recommended settings" (in Graphics & system) checks this PC: graphics card and
   its memory, monitor resolution and refresh rate, RAM, processor threads
   and Windows' GPU scheduling. It shows what it found and what it would
   set, and sets it only if you agree. Measured on one PC (RTX 4070 SUPER
   12 GB, 1440p); for other hardware its choices are rules, not tests.
   - First time, and after an update of Ocean Drive: the title's shaders are
     translated behind a loading screen (2 to 5 minutes).
   - Every time: the pipelines earlier runs asked for are compiled (seconds;
     minutes after an update of Ocean Drive or of the graphics driver).
   - The first time you reach a scene, its pipelines are compiled while you
     play (short hitches). They are remembered; the next start compiles them
     ahead.
5. While playing, F1 opens the settings. Each one says whether it takes
   effect "at once" or "after restart". "Controls", "Restart the game" and
   "Quit the game" are there too.

Controls
--------
Keyboard and mouse use the game's active input actions. Controls has
separate tabs for walking, driving, flying and menus, with two bindings
per action. No mode toggle is needed.

By default, W/S moves on foot, accelerates or brakes while driving, and
controls throttle while flying. A/D rolls left/right, Numpad 2/8 pitches the
nose up/down, and Numpad 4/6 yaws left/right. F loots and enters or exits
vehicles, Shift or Mouse 4 sprints, and middle mouse or Tab opens the weapon
wheel. Q takes cover
and M opens the map.
Hold Shift and H together when the boat tutorial shows both Focus icons.

Open Controls from the launcher or through F1 during play. The mouse
sensitivity slider ranges from 0.1x to 20x. Binding and sensitivity
changes are read while the game runs. A gamepad works alongside them.
The action relay supports the retail Series 1.0.2.1 build with hash
b99f876b74d4a77f03af5f878223b27bd647b5c35a79d5decd9f716504239e93.

Supported shared prompt icons use the first keyboard binding from the
action settings when the prompt library loads. Restart after rebinding
to refresh these icons. Set KEY_PROMPTS=0 under Further switches to use
the original controller prompts.

Ocean Drive installs keyboard bindings on the game's own actions at startup.
Restart after changing bindings. To compare with the older input relay, set
TITLE_BINDINGS=0 under Further switches.
Add --input-audit to log native sources as actions activate and changes
to the virtual pad buttons, movement stick, and triggers.
Add --victyx to try copy ordering and the experimental NVIDIA read-only
buffer-view fallback. Further switches can disable each change for comparison.
The All actions tab searches the action list recorded from the title.
Every entry has a default and can be rebound. Use the arrows to navigate
the phone and Backspace to close it. Z reveals the HUD. Use Page Up/Down
for sniper zoom. In native mode, left click sends melee or item use
unless aim is held. Hold right click and left-click to fire, or use C
to hip-fire. X also sends melee or item use.
Hold middle click or Tab for the weapon wheel. V selects the item wheel,
G opens the emote wheel, and L controls the headlights.

The shared trigger icons show the driving bindings. The Xbox HUD reuses
those icons for some other actions.

Settings
--------
Resolution       1080p class = Series S profile (lightest);
                 1440p or 4K = Series X profile.
DLSS             Off / DLAA / Quality / Balanced / Performance. NVIDIA only,
                 needs the Streamline folder.
Frame Generation RTX 40 or later, with DLSS. Experimental.
Display          Fullscreen (borderless) / borderless window / window.
VRAM limit       The most video memory the layer plans with. Auto = what
                 Windows reports for your card.
Texture loading  All detail loaded (12 GB or more) / detail on demand.
Frame rate       The title's own 30 fps / a 60 fps target (experimental).
Process priority Normal / above normal / high.
Further switches One NAME=value a line; see the repository's README.

The launcher batches eligible D3D12 upload dispatches. Set
NATIVE_SEND_SCATTER=0 in Further switches for an individual-dispatch comparison.

Where things are
----------------
Settings   %LOCALAPPDATA%\OceanDrive\launcher.ini
Logs       %LOCALAPPDATA%\OceanDrive\logs   (attach the newest to a bug report)
Caches     %LOCALAPPDATA%\victory\cache   (shaders and pipelines; safe to delete)
Saves      %LOCALAPPDATA%\victory\data
Add --save-audit to log save-provider status, checkpoint reads, and save
updates in the launcher log. Save contents are never logged.
Bindings   %LOCALAPPDATA%\OceanDrive\ocean-drive-action-bindings.txt
Camera     %LOCALAPPDATA%\OceanDrive\ocean-drive-controls.txt

Known problems are listed in the release notes and the repository's README.

Ocean Drive 0.1.1 includes the Foxhound v0.8.2 integration described in source/README.md.
Optional AMD FSR 3 generation needs AMD's signed FidelityFX runtime DLLs in fidelityfx/ beside victory.exe.

Ocean Drive 0.1.3 launcher
-------------------------
Play is always available in the bottom bar. Graphics & system contains graphics
and advanced switches; Files contains game, Streamline and cache paths.
Keyboard & mouse, Credits and Follow SpaYco on X are in the navigation rail.
Updates checks for releases in the background; automatic checks can be disabled.
Choose Download & install to update when the game is closed. The package is
verified and previous files are backed up before replacement. Settings, saves
and game files are preserved. The launcher restarts after installation.
The official feed must be published before checks can find a release. A missing
feed never prevents playing. Source/docs/launcher-updates.md explains hosting
and publishing the feed; no hosting passwords are included in this package.

Ocean Drive 0.1.4 uses the self-hosted update feed by default:
https://vps-3a0340d4.vps.ovh.ca/updates/stable.json
Source and releases: https://vps-3a0340d4.vps.ovh.ca/SpaYco/OceanDrive

Ocean Drive 0.1.5
-----------------
The official site and update host is https://oceanport.site/ . Updates require
a publisher signature. A connection failure offers a dialog to change just
the domain, keeping the same update and report paths.
Upload logs lets you select a run and send a private diagnostic report, with
optional notes. Common user paths and secret fields are redacted. Nothing is
sent until you click Send logs. Keep the report ID for follow-up.
