# eSIM panel for GL.iNet Slate 7

Brings the **APPLICATIONS → eSIM Management** page to a GL.iNet Slate 7
(GL-BE3600) with an external Quectel modem — a router GL.iNet never shipped eSIM
support for.

Tested on firmware **4.9.0** with a **Quectel RM520N-GL** attached over USB
through an M.2 adapter, and a JMP eSIM Adapter (a programmable eUICC card).

## Why this exists

Slate 7 is not on GL.iNet's eSIM support list. That list only covers routers
with a built-in modem: GL-X3000 (Spitz AX), GL-XE3000 (Puli AX), GL-X2000,
GL-E750V2.

The odd part: Spitz AX ships the **same RM520N-GL** that many people plug into a
Slate 7 over USB, and the modem reads and writes eUICC perfectly well. Three
separate things stand in the way, and all three are fixable.

| Missing piece | Problem | Fix |
|---|---|---|
| UI component | not in the image | `opkg install gl-sdk4-ui-esim` — the package **is** in the ipq53xx feed |
| Menu entry | gated on the `esim_support` hardware flag, which the Slate 7 RPC never reports | drop the `hardware` key from `/usr/share/oui/menu.d/esim.json` |
| Backend `/sdk/v1` | no daemon in the image or the feed; nginx logs `open() "/www/sdk/v1" failed` | `esim-shim`, the CGI script in this repo |

The router's RPC only ever reports five hardware flags: `build_in_modem`,
`get_wifi_mlo_support`, `mcu_support`, `platform_support` and
`temperature_support`. So `esim_support` can never be true and the menu entry
stays hidden forever.

## What works

- EID, ICCID, IMSI of the active profile
- eSIM storage (free / total)
- Profile list with the active one marked
- Enable / disable a profile
- Rename a profile
- Delete a profile
- **Download a new profile** from a QR activation code

All of it was exercised on real hardware, not just read off a spec.

## Requirements

- GL.iNet Slate 7 (GL-BE3600), firmware 4.x
- A Quectel modem on USB in QMI mode (`AT+QCFG="usbnet"` = 0) exposing `/dev/ttyUSB0..3`
- A programmable eUICC card (JMP eSIM Adapter, esim.me, 5ber and friends)
- SSH access to the router

## Install

```sh
scp esim-shim      root@192.168.8.1:/www/cgi-bin/esim-shim
scp esim-shim.conf root@192.168.8.1:/etc/nginx/gl-conf.d/esim-shim.conf
scp install.sh     root@192.168.8.1:/tmp/
ssh root@192.168.8.1 sh /tmp/install.sh
```

`install.sh` pulls `gl-sdk4-ui-esim`, unhides the menu entry, installs `lpac`,
points it at the AT backend and restarts nginx. Stock configs are left alone:
`gl-conf.d/*.conf` is included into `server{}` by the firmware itself.

Then open the admin panel and **hard-refresh** with `Ctrl+Shift+R` — the menu
list is cached aggressively.

Sanity check, no hardware needed:

```sh
sh /www/cgi-bin/esim-shim selftest
```

## Uninstall

```sh
opkg remove gl-sdk4-ui-esim
rm /www/cgi-bin/esim-shim /etc/nginx/gl-conf.d/esim-shim.conf
/etc/init.d/nginx restart
```

A firmware upgrade wipes all of this, so reinstall afterwards.

## How it works

The web UI does **not** use the router's RPC. It posts to a plain endpoint:

```js
M = (method, params) => x.post("/sdk/v1", { txId, method, ...params })
```

`esim-shim` answers those posts: `status`, `info2`, `enable`, `disable`,
`delete`, `nick`, `install`, `progress`. Underneath it uses `gl_modem` for AT,
raw ES10c APDUs for switching, and [lpac](https://github.com/estkme-group/lpac)
for downloads, renames and deletes.

### Gotchas worth knowing

**Writes do not work over `AT+QESIM`.** On RM520N-GL `enable_profile` and
`nickname` return a bare `ERROR` while reads succeed. This is a known Quectel AT
quirk: the JMP wiki tells you to patch lpac before building it, and modern lpac
replaces AT with QMI for exactly this reason. Switching is done with ES10c APDUs
over a logical channel to ISD-R instead:

```
AT+CCHO="A0000005591010FFFFFFFF8900000100"   -> channel
AT+CGLA=<ch>,<len>,"<APDU>"
AT+CCHC=<ch>
```

**The `A0` wrapper is mandatory.** `profileIdentifier` is an ASN.1 CHOICE, so it
needs an explicit context tag. Without it the eUICC answers `6F00`, which reads
exactly like a card refusing to cooperate:

```
wrong: BF31 0F      5A0A <iccid> 8101FF   -> 6F00
right: BF31 11 A00C 5A0A <iccid> 8101FF   -> BF31 03 800100 + 9000
```

ICCID goes in nibble-swapped (`8933...` becomes `9833...`); an odd-length one is
padded with `F`, which lands in the high nibble of the last byte after the swap.

**Two processes fight over the AT port.** `modem_AT` from the GL.iNet cellular
stack sits on `MI_02` (`/dev/ttyUSB2`) permanently. Short commands slip between
its requests, but a long lpac session — a profile download runs dozens of APDUs —
falls apart silently and hangs forever. The shim therefore talks to `MI_03`
(`/dev/ttyUSB3`), which also accepts AT and is idle in QMI mode.

**`AT+QESIM` lies about nicknames.** It serves them from a modem-firmware cache,
so right after a rename it still reports the old name. The profile list is read
through `lpac profile list` and parsed with the stock `jsonfilter`.

**lpac holds the port exclusively.** An aborted `profile download` lingers and
every later operation fails with a confusing error. Diagnose with
`ps | grep lpac`, clear with `killall lpac`. All calls here are wrapped in
`timeout`: 600 s for downloads, 120 s otherwise.

**The UI fires several requests at once.** `status`, `info2` and `GetEIDInfo` go
out together against a single AT port, so the shim serialises them with an
atomic `mkdir` lock and caches `status` for 10 seconds. After a profile switch
the eUICC does a REFRESH and the modem returns blanks for a few seconds, hence a
pause plus one retry, otherwise the profile list flashes empty.

## After installing a new profile: APN and roaming

A freshly downloaded profile will not reach the internet on its own. The router
stores settings **per ICCID** and has none for the new one, so it walks its
MCC/MNC APN database and gives up:

```
try apn:internet.mvno.mobi -> try apn:rabo -> try apn:truphone.com
Dial failed for all APNs ret:28691
```

Ask the modem which APN the network actually handed out:

```sh
gl_modem -B 2-1 -U 1 AT 'AT+CGCONTRDP=1'
# +CGCONTRDP: 1,5,"internet",<ip...>     <- that one
```

Then write it down, using the ICCID exactly as the router sees it — usually with
a trailing `F` (check with `logread | grep -i iccid`):

```sh
I=89000000000000000001F
uci set glmodem.$I=sim
uci set glmodem.$I.proto='qmi'
uci set glmodem.$I.device='/dev/cdc-wdm0'
uci set glmodem.$I.node='2-1:1.4'
uci set glmodem.$I.apn='internet'
uci set glmodem.$I.ip_type='IP'
uci set glmodem.$I.auth='NONE'
uci set glmodem.$I.roaming='1'
uci set glmodem.$I.ttl='65'
uci commit glmodem
/etc/init.d/gl_cellular_manager restart
```

**`roaming='1'` is not optional.** Travel eSIMs always roam, and without the flag
the manager never even attempts to dial. After the restart the modem spends about
a minute in `cell status[SEARCH]`, which is normal.

## esim.ps1

Unrelated to the router: a small PowerShell helper for when the modem is plugged
into a Windows box. It finds the AT COM port itself, since the number changes on
every reconnect.

```powershell
.\esim.ps1 list        # profiles, active one marked '>'
.\esim.ps1 eid
.\esim.ps1 selftest
```

`switch` is included but will fail for the AT reason described above. Switch from
the router instead.

## Notes

- This modifies stock GL.iNet firmware. Nothing here is a security bypass: the UI
  package comes from GL.iNet's own feed, and the menu change is one key in a JSON
  config. It is still a modification, and it may affect your warranty.
- GL.iNet temporarily removed eSIM from X3000/XE3000 in 4.9 ("due to cellular
  code refactoring... will be supported in a subsequent release"), which is why
  no backend ships anywhere in the 4.9 branch.
- No third-party code is redistributed here. `lpac` and the GL.iNet packages are
  fetched from their own sources at install time.

## Credits

- [lpac](https://github.com/estkme-group/lpac) — the eUICC LPA doing the heavy lifting
- [Soprani.ca / JMP wiki](https://wiki.soprani.ca/eSIM%20Adapter/lpac) — for the note about Quectel AT quirks that unblocked this
- GSMA SGP.22 — for the ES10b/ES10c command structures

## License

MIT — see [LICENSE](LICENSE).
