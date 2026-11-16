# The live camera (Spotlight)

An unattended FFXI client - the *spectator* - watches one world bot at a time
from a free camera that circles it; its window is streamed to the website's
Spotlight page. A director on the website picks the bot; sponsors can put a
bot on camera.

```
spectator client ──(window capture, NVENC)── ffmpeg ──RTSP──▶ MediaMTX ──HLS──▶ website /live/cam/ ──▶ viewers
     ▲  botcam addon: follows the bot, drives the camera
     │  BOTCAMSET / BOTCAM lines (hidden)
map server (scripts/globals/botcam.lua) ◀── !worldbot cam <id> ── website director / sponsors (camera.py)
```

## Pieces

| Where | What |
|---|---|
| `Ashita-v4beta-4.16-final/addons/botcam/botcam.lua` | follows the bot (client /follow), circles it with the camera (writes the client's camera position + look-at each frame, found by fixed routes from FFXiMain.dll), pulls in for walls |
| `Ashita.../config/boot/mimicxi-spectator.ini`, `scripts/spectator.txt` | the spectator client's profile: 1280x720 window, no sound, only `botcam` + `autologin` |
| `scripts/globals/botcam.lua` | server: spectators, wall distances (`GetCamClearance`, the zone's line-of-sight mesh), following the bot between zones, `botcam.camera()` switching |
| `scripts/commands/botcam.lua` | `!botcam <bot> \| auto \| spectator on\|off \| off` |
| `scripts/commands/worldbot.lua` | `!worldbot cam <charid> [by <who>]` - what the website queues |
| `src/map/packets/c2s/0x05e_maprect.cpp` | a spectator's zone lines are refused (the server moves it instead) |
| `tools/web_creator/camera.py` | the director, `/api/spotlight/camera`, sponsor picks, `/live/cam/...` (passes MediaMTX's HLS on) |
| `tools/stream/stream.ps1` | MediaMTX + ffmpeg capturing the spectator's window |
| `tools/stream/spectator.ps1` | watchdog: keeps the client and the stream running |

`client/` holds copies of the spectator client's files (the botcam addon, the
boot profile and its script) - copy them into the Ashita folder at the same
paths. Never the login file: `config/spectator-login.json` (xiloader's
`--json-file`) stays only in the Ashita folder.

`bin/` (ffmpeg 9.0.2 essentials from gyan.dev, MediaMTX 1.21.4 from GitHub,
both checksum-verified) is not in git - download them again into `bin/` if it's missing.

## One-time setup

1. An account and character for the spectator (here: `Spectator`), with a GM
   level (it's set up as a GM). Its only character - `autologin 0` in
   `scripts/spectator.txt` picks the FIRST slot (the count starts at 0).
2. Log in on it once and type `!botcam spectator on`. From then on the server
   sets it up on every login: hidden, ignored by mobs, invisible (costume 50),
   on the director.
3. Names over characters stay on the stream (the game's own name display).
4. Create `Ashita.../config/spectator-login.json` with the spectator account
   (xiloader's `--json-file` login file). Only you edit this file - it holds
   the password; it's never in git.

## Running it unattended (once)

```
powershell -ExecutionPolicy Bypass -File tools\stream\install-spectator-task.ps1
```

Asks for administrator rights once, then registers the scheduled task
"MimicXI Spectator": it starts the watchdog below at logon and checks every
minute that it's running. From then on nothing needs doing at the machine:

- a client left disconnected (the map server restarted under it) is closed
  after 90 s and logged in again;
- a watchdog that stopped is started again within a minute;
- editing `spectator.ps1` takes effect by itself (the running copy notices and
  exits; the task starts the new one).

For a remote machine, turn on automatic sign-in too: the task runs in your
desktop session, which must exist after a restart. `-Remove` takes the task away.

## Running it by hand

```
powershell -ExecutionPolicy Bypass -File tools\stream\spectator.ps1 -Character <spectator name>
```

Run it from an **administrator** PowerShell: the game runs elevated, and only
an elevated watchdog can close a client that got stuck.

Starts the client (logs in, picks the character), and the stream once its
window is up. It never starts a second client while one is logging in, while
any client sits at the login/character screen, or while the server still has a
session for the character (a login then is refused "already logged in" - it
waits for the old session to clear). A launch that hasn't reached the game in
4 minutes is closed and tried again. The client window must not be **minimised** (capture stops);
covered by other windows is fine. Stop: create `tools\stream\spectator.stop`.

The website needs nothing else: the Spotlight page switches to the live camera
when the stream is up and a spectator is online, and back to the map view when not.
