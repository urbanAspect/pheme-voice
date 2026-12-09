# Pheme: notes for agents

Pheme forwards a Windows PC's mic and speakers to a Linux server over SSH, so voice
tools on the server (Claude Code `/voice`, arecord, ...) hear the PC. A CLI tool:
`Install.cmd` -> `pheme.ps1` on Windows, `server.sh` run over SSH on the server.
The user wants it to stay small: no GUI, tray app, Start menu entries or legacy/migration code.

## Data path

```
Windows default mic -> WSLg PulseAudio (/mnt/wslg/PulseServer, source "RDPSource")
  -> socat in WSL, 127.0.0.1:24713 (WSL distro, run as root)
  -> Windows ssh.exe -R /run/user/<uid>/pheme-<time>.sock:127.0.0.1:24713  (alias "pheme"),
     remote command: ln -sfn <that socket> /run/user/<uid>/pheme.sock && exec sleep infinity
  -> server: PULSE_SERVER=unix:/run/user/<uid>/pheme.sock (a link to the newest socket) in interactive shells
```
Playback goes back the same way to `RDPSink`, the Windows default output.

## Where things live

| PC (Windows) | |
|---|---|
| `%LOCALAPPDATA%\Pheme\` | `pheme.ps1`, `server.sh`, `config.json`, `ssh_config`, `tunnel.log`, `state.txt` |
| `%LOCALAPPDATA%\Microsoft\WindowsApps\pheme.cmd` | the `pheme` launcher on PATH |
| `~\.ssh\pheme_ed25519` | our own key, comment `pheme@<COMPUTERNAME>` |
| Scheduled task `Pheme` | runs `pheme.ps1 run` (the reconnect loop) at logon |
| `~\.wslconfig` | may contain `networkingMode=mirrored` (backup `*.pheme-backup`) |

| Server | |
|---|---|
| `~/.config/pheme/` | `env.sh`, `client.conf` (shm/memfd off), `cleanup.sh`, `status.sh`, `test.sh` |
| `~/.bashrc` (and `~/.zshrc`) | block between `# >>> pheme >>>` and `# <<< pheme <<<` sources env.sh |
| `~/.asoundrc` | ALSA default -> pulse (only if it was created by Pheme; same markers) |
| `/run/user/<uid>/pheme-<time>.sock` | one forwarded socket per connection |
| `/run/user/<uid>/pheme.sock` | link to the newest one; dangling while the tunnel is down |

## Debugging order

The user runs `pheme status` on Windows and pastes the output. It checks these in order:
task -> WSL -> bridge -> tunnel (plus `state.txt`) -> server reachable -> server socket
-> which PC the server hears -> mic -> shell setup, and shows the last log lines.

Checks you can run yourself on the server:
```bash
S=/run/user/$(id -u)/pheme.sock
ls -l /run/user/$(id -u)/pheme*.sock; ss -xl | grep pheme   # link target exists AND sshd listens on it?
export PULSE_SERVER=unix:$S PULSE_CLIENTCONFIG=$HOME/.config/pheme/client.conf
pactl info | grep -E 'Host Name|Default Source'     # should name the user's PC and RDPSource
timeout 2 parecord --raw --format=s16le --channels=1 --rate=44100 > /tmp/t.raw; ls -l /tmp/t.raw   # 0 bytes = dead path
# which audio env does a running Claude have?
for p in $(pgrep -u $USER -x claude); do echo $p; tr '\0' '\n' </proc/$p/environ | grep ^PULSE_; done
```
Your own shell lacks PULSE_SERVER: `~/.bashrc` returns early in non-interactive shells,
so always export it yourself, as above.

## Log messages

| `tunnel.log` / `pheme status` says | Meaning | Fix |
|---|---|---|
| `kex_exchange_identification ... Connection reset`, `connect ... timed out`, `Unknown error`, `Connection closed by <ip> port 22` | VPN down or flapping | Nothing to do; the loop retries every 10 s |
| `remote port forwarding failed for listen path` | Only from versions before per-connection sockets: a dead session still held the fixed `pheme.sock` | Update Pheme (`git pull`, `Install.cmd`) |
| `Expected 1 memfd fd ... Protocol error` | Pulse client tries shared memory, which can't cross SSH | `PULSE_CLIENTCONFIG` must point to `client.conf` |
| Server socket up, but `pactl` connection refused / 0 bytes recorded | Bridge behind the tunnel is dead (WSL restarted) | `pheme off; pheme on` |
| Claude `/voice`: no audio / error, but `pheme status` is all OK | The Claude session has an old or no PULSE_SERVER | Kill the VS Code **terminal** (not just claude), open a new one, check `echo $PULSE_SERVER` |
| Peak level silent / quiet, muffled sound | Wrong Windows input, or a Bluetooth headset mic (hands-free profile = phone quality, and it ruins music) | Choose another input in Windows Sound settings |
| `There is no distribution with the supplied name` | Distro name was quoted (`-d "Ubuntu"`); wsl.exe keeps the quotes | Never quote `-d`; use `Invoke-Spin` with an argument array |

## Design decisions (don't undo)

- **Windows ssh, not WSL ssh:** some VPN clients give WSL the VPN address but not its routes ("No route to host").
- **One socket per connection, plus a link:** after a VPN drop the server keeps the dead SSH session (and its listening socket) for ~2 h, because there is no `ClientAliveInterval` and we have no root. With one fixed path every reconnect failed with "remote port forwarding failed". The dead session's sshd hides its fds, so it can't be found and killed either. `cleanup.sh` removes per-connection sockets nobody listens on.
- **The run loop makes exactly one ssh call per attempt** (the tunnel itself runs `cleanup.sh` remotely). A separate cleanup call once hung for hours across laptop sleep, freezing the loop. The tunnel call is bounded by ConnectTimeout and ServerAlive. Fast failures back off 10 -> 60 s, because the server (OpenSSH 8.9, MaxStartups 10:30:100) drops new connections when many are still unauthenticated.
- **`pheme on` restarts the loop** (Stop-All, then start the task), so it also recovers a stuck one. `pheme status` flags a step older than 2 min as stuck.
- **`Invoke-Spin` runs commands as a background job,** not `Start-Process`, so arguments are passed exactly as given.
- **The mic test records by byte count** after the first audio arrives: opening the stream over the tunnel takes ~1.4 s. Playback is padded with silence because the waking output device swallows the start.

## Developing

- Windows PowerShell **5.1** compatible: ASCII only, no `?:` or `??`, and write `[Math]::Min(1.0, ...)` (an int literal picks the int overload).
- `.gitattributes`: `.ps1`/`.cmd` CRLF, `.sh` LF.
- No Windows here. Parse-check with pwsh on Linux (download the tarball to the scratchpad, call `Parser]::ParseFile`) and test functions by dot-sourcing them from the AST. Test `server.sh` with `HOME=<tmpdir>`.
- Bandwidth: raw PCM, ~706 kbit/s while recording (44.1 kHz mono), ~1.4 Mbit/s stereo playback, ~0 when idle.
