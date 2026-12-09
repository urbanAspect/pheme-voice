# Pheme

Use your Windows PC's microphone and speakers on a Linux server you SSH into, for
example for Claude Code `/voice` in a VS Code Remote-SSH terminal.

```
Windows default mic -> WSLg sound server -> socat (WSL, 127.0.0.1:24713)
    -> Windows ssh -R -> /run/user/<uid>/pheme.sock on the server -> PULSE_SERVER
```

## Get it

```powershell
git clone https://github.com/urbanAspect/pheme-voice.git
.\pheme-voice\Install.cmd
```
To update: `git pull`, then run `Install.cmd` again (keeps your settings).

## Setup (once)

1. If the server sits behind a VPN, connect to it.
2. Run **`Install.cmd`**.
3. Answer: server address, your server user name.
4. Passwords you may be asked for:
   - **Server password**, once, to install an SSH key (`~/.ssh/pheme_ed25519`).
   - **Windows admin**, only if WSL or the OpenSSH client is missing.
   - **New WSL username/password**, only if no Linux distribution exists yet.
   - **sudo on the server**, only if `pulseaudio-utils` / ALSA plugins are missing.
5. On the server, open a **new** terminal, start `claude`, type `/voice`, hold Space.

Everything else is automatic. WSL, Ubuntu and socat get installed if they are
missing. The server needs no root. The tunnel starts at Windows login and
reconnects about 10 s after the network (or VPN) comes back.

Requirements: Windows 11 (for WSLg), SSH access to the server, PulseAudio client
libraries on the server (the installer checks for them).

## Commands

Open a new terminal after installing, then:

| Command | What it does |
|---|---|
| `pheme status` | Checks every part in order, with a fix hint for anything broken, plus the last log lines |
| `pheme test` | Waits for Enter, counts down, records 5 s, plays it back and judges the level |
| `pheme on` / `off` | Starts or stops the tunnel (`off` = the server can no longer hear you) |
| `pheme log` | Last 30 log lines (one line each time the tunnel drops, with the reason) |
| `pheme uninstall` | Removes everything on the PC and the server (WSL itself is kept) |

## Privacy

Audio travels inside SSH. On the server the socket is readable only by your user,
so other users cannot listen. But **root, and any program running as you on the
server, can record your mic while the tunnel is up**. Use `pheme off`, or a hardware
mute key, when you don't need it. Windows shows its mic-in-use icon while
something records.

## When it doesn't work

Run `pheme status`. It checks each part in the order they depend on each other
(task, WSL, bridge, tunnel, server, socket, mic, shell setup), marks each
`[OK]` / `[!!]` / `[XX]`, says what to do, and shows why the tunnel last dropped.
Paste its output when asking for help.

Things it can't see from the PC:
- **Your terminal on the server.** `echo $PULSE_SERVER` must print
  `unix:/run/user/<uid>/pheme.sock`. Terminals and Claude sessions opened
  before the install need to be reopened.
- **Audio quality.** Muffled or silent means the wrong Windows input
  (Settings > System > Sound > Input). The tunnel never changes the audio.

Notes:
- Windows' own ssh carries the tunnel, not WSL's. Some VPN clients don't give
  WSL a route to the networks behind the VPN.
- If Windows can't reach WSL on localhost, the installer offers to switch WSL to
  "mirrored" networking. It backs up `.wslconfig` first.
## License

MIT, see [LICENSE](LICENSE).
