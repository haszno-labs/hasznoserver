<div align="center">

<img src="assets/logo.svg" alt="" width="72">

# hasznoserver

**A buildeket és a teszteket egy félretett linuxos gép futtatja. A saját géped gyors marad.**

<a href="README.md"><img src="assets/gb.svg" alt="🇬🇧"> English</a> &nbsp;·&nbsp; <img src="assets/hu.svg" alt="🇭🇺"> **Magyar**

[![test](https://github.com/haszno-labs/hasznoserver/actions/workflows/test.yml/badge.svg)](https://github.com/haszno-labs/hasznoserver/actions/workflows/test.yml)

<img src="assets/how-hu.svg" alt="A géped SSH-n elküldi a commitot, a szerver sorban lefuttatja, és visszaküldi a kimenetet" width="860">

</div>

Otthoni vagy irodai linuxos gépből olyan szervert csinál, amely a fejlesztőgéped helyett végzi a nehéz munkát
(típusellenőrzés, build, teszt). Mi is ezzel építjük a [Hasznót](https://haszno.com).

## Miért van

Több AI-ügynök dolgozik egyszerre ugyanazon a gépen, és mindegyik buildel meg tesztel. Pár ilyen egymás mellett
elfogyasztja a memóriát, a gép befagy, a böngésző és a szerkesztő leáll. Ha ugyanezt felhőben futtatod, percdíjat fizetsz.

Egy félretett gép 16 GB memóriával erre elég. Ez a csomag ennyit ad hozzá:

- **Sor.** Egyszerre két nagy ellenőrzés futhat. Ha van elég memória, mellettük még négy kicsi is futhat,
  mindegyik a saját másolatában. Egy szkripttesztnek (`node --test <fájlok>` vagy `bash ….test.sh`, `--db` nélkül) külön helye van.
- **Csak a commitolt kód megy át**, és abból is csak az, ami a szerveren még nincs meg. A `.env` fájlod nem.
- **Kis ellenőrzés** a Vitest futtatása megadott fájlokon vagy almappákon, illetve egy csomag típusellenőrzése
  (`pnpm --filter app typecheck` vagy `pnpm exec tsc --noEmit`). Legfeljebb 12 megadott Vitest-tesztfájl vagy egy
  típusellenőrzés megelőzi a várakozó buildeket. A teljes projektet ellenőrző `pnpm typecheck` is előremegy, de nagy hely kell neki.
- **Semmi nem fut le kétszer.** Ha ugyanaz a commit ugyanazzal a paranccsal egy napon belül átment, az eredményt kapod vissza
  (egy parancsnál, vagy `&&` jellel összefűzötteknél).
- **Új commit leváltja a régit.** Ugyanannak az ágnak a régebbi ellenőrzése leáll, és a következő indul.
- **Ami elakad, leáll.** Öt perc haladás nélkül vagy 90 perc összesen: vége, jön a következő.
- **Eldobható Postgres** a teszteknek (`--db`), a memóriában, minden futáshoz új.

## Ami kell

- **Szerver:** Linux systemd-vel (Ubuntu 24.04-en próbálva), SSH-szerver (`sudo apt install openssh-server git`), Node 20
  vagy újabb, legalább 8 GB memória (16 ajánlott), 25 GB szabad hely. Az Ubuntu saját `nodejs` csomagja túl régi lehet:
  a [nodesource](https://github.com/nodesource/distributions) oldaláról telepítsd, ne snapből.
- **A te géped:** Linux, bash, git, Node, ssh. (macOS-en nem próbáltuk.)
- **A projekt:** git, `pnpm-lock.yaml` vagy `package-lock.json`. Más projektnél a függőségeket a parancsod telepítse.

## Beállítás

**1. Külön felhasználó a szerveren**, `sudo` jog nélkül:

```bash
sudo adduser --disabled-password checks
```

**2. SSH-kulcs.** A saját gépeden (az első sor csak akkor kell, ha még nincs `~/.ssh/id_ed25519.pub` fájlod):

```bash
ssh-keygen -t ed25519
scp ~/.ssh/id_ed25519.pub te@szerver:/tmp/checks.pub
```

A szerveren, a saját felhasználóddal:

```bash
sudo install -d -m 700 -o checks -g checks /home/checks/.ssh
sudo install -m 600 -o checks -g checks /tmp/checks.pub /home/checks/.ssh/authorized_keys
```

Aztán lépj be egyszer kézzel (`ssh checks@szerver`), fogadd el a szerver ujjlenyomatát, és lépj ki (`exit`). Ha a kulcsodnak jelszava van,
legyen az `ssh-agent`-ben. Másik port vagy közbenső gép a `~/.ssh/config` fájlba való. Ha a szerver másik hálózaton van,
használj magánhálózatot, például Tailscale-t. Az SSH-t ne nyisd ki az internet felé, és kapcsold ki a jelszavas belépést.

**3. A csomag a saját gépedre:**

```bash
git clone https://github.com/haszno-labs/hasznoserver ~/hasznoserver
mkdir -p ~/.local/bin && ln -s ~/hasznoserver/bin/hasznoserver ~/.local/bin/hasznoserver
hasznoserver setup checks@szerver
```

A `setup` megnézi, mi hiányzik, a szerveren a `~/gate` mappába teszi a pnpm-et és a Postgrest, és megjegyzi a szervert.
Rendszergazdai jogot nem kér, és újra is futtatható. Ha a parancsot nem találja a géped, lépj be újra: az új
`~/.local/bin` mappát csak akkor veszi észre.

## Használat

A projekted mappájában, commit után:

```bash
hasznoserver check "pnpm run build"
hasznoserver check --db "pnpm exec vitest run test/auth.test.ts"
hasznoserver status
```

<img src="assets/check.svg" alt="Egy ellenőrzés a terminálból" width="720">

A kilépési kód a parancsodé. A **96** azt jelenti, hogy nincs eredmény, és az üzenet megmondja, miért: a szerver nem
elérhető, újabb commit érkezett, a függőségek telepítése nem sikerült, az ellenőrzés elakadt, vagy elfogyott a memória.

AI-ügynöknek ennyi elég a `CLAUDE.md` vagy `AGENTS.md` fájlba:

```
Build, teszt és típusellenőrzés nem fut ezen a gépen. Commitolj, aztán: hasznoserver check "<parancs>".
A 96-os kilépési kód nem teszteredmény: olvasd el az üzenetet. A szerver nem elérhető: kérd még egyszer. A telepítés nem
sikerült, az ellenőrzés leállt, vagy elfogyott a memória: előbb az okot javítsd. Újabb commit jött: ne ismételd.
```

## A Claude Code-ban is látszik

A `hasznoserver hud` ugyanezt írja ki néhány színes sorban, és megjelöli annak a commitnak az ellenőrzését, amelyiken éppen
állsz. A `~/.claude/settings.json` fájlba:

```json
{ "statusLine": { "type": "command", "command": "~/.local/bin/hasznoserver hud", "refreshInterval": 10 } }
```

A szervert az összes munkamenet együtt legfeljebb 10 másodpercenként kérdezi, az állapotsort sosem váratja, és ha a
szerver üres vagy nem elérhető, nem ír ki semmit.

### A FreeSwarmmal együtt

A [FreeSwarm](https://github.com/opencue/freeswarm) kis feladatokat futtat egymás mellett ingyenes modelleken, és saját
állapotsora van. A kettő összeillik: a gépeden sok munkás szerkeszt, a commitjaikat egyetlen sor ellenőrzi a szerveren.

<img src="assets/hud-freeswarm.svg" alt="A Claude Code állapotsora: a szerver sora, alatta a FreeSwarm munkásai" width="720">

Mentsd el ezt `~/.local/bin/statusline` néven, tedd futtathatóvá (`chmod +x`), és ezt írd a fenti `command` helyére:

```bash
#!/usr/bin/env bash
input=$(cat)
~/.local/bin/hasznoserver hud <<< "$input"
~/.local/bin/claude-fcc-hud <<< "$input"
```

**A logókhoz** betűtípus kell, és olyan terminál, amelyben egy-egy karakternek külön betűtípus adható. A
[kittyben](https://sw.kovidgoyal.net/kitty/) másold az `assets/HasznoserverMarks.ttf` fájlt a `~/.local/share/fonts` mappába,
írd az alábbi sort a `kitty.conf` fájlba, és a `~/.local/bin/hasznoserver hud` elé tedd oda: `HASZNOSERVER_LOGO=1`. Utána
indítsd újra a kittyt. A betűtípus nélkül sima karakterek látszanak.

```
symbol_map U+1F9FF,U+1F41D Hasznoserver Marks
```

## Beállítási lehetőségek

| | |
| --- | --- |
| `--db` | eldobható Postgres; a címe a `DATABASE_URL` és a `TEST_DATABASE_ADMIN_URL` változóban van |
| `--ready` | beolvasztás előtti utolsó ellenőrzés: előrébb kerül a sorban, ha az ágban benne van a legfrissebb `origin/main` |
| `HASZNOSERVER_SSH` | erre az egy parancsra másik szerver a megjegyzett helyett |
| `HASZNOSERVER_GATE` | a projekted teljes ellenőrzése, alapból `pnpm gate`; a `--ready` csak ezzel a paranccsal számít |
| `REMOTE_CHECK_FRESH=1` | fusson újra akkor is, ha ugyanez a commit már átment |

Amit nem kezel: sekély (shallow) klón (előbb `git fetch --unshallow`), almodulok (submodule) és Git LFS-fájlok.

## Összekötés a Hasznóval

A sor a Haszno nélkül is működik, fiók nem kell hozzá. Ha van Haszno-boltod, ugyanezen a mindig bekapcsolt gépen egy
ügynök vagy egy szkript a boltodat is figyelheti.

1. Készíts **olvasási** kulcsot: [haszno.com → API-kulcsok](https://haszno.com/app/api-kulcsok).
2. Ehhez ne a `checks` felhasználót használd, hanem egy másikat. Amit ellenőrzésre küldesz, az a `checks` nevében fut,
   és elolvashatná a kulcsot.
3. A másik felhasználóval, ha Claude Code van a gépen:

```bash
claude mcp add haszno -e HASZNO_API_TOKEN=haszno_xxxx -- npx -y @haszno/mcp
```

A kulcs ott marad annak a felhasználónak a Claude-beállításaiban és a parancselőzményeiben: olvasási kulcsot adj, és töröld az
oldalon, ha már nem kell.

Utána kérdezhetsz tőle például piaci árakat, kulcsszavakat vagy a boltod termékeit. Parancssorból a
[haszno-cli](https://github.com/haszno-labs/haszno-cli) tudja ugyanezt, például az új rendelések figyelését:
`haszno orders watch --json`. Minden eszköz leírása: [haszno-mcp](https://github.com/haszno-labs/haszno-mcp).

## Biztonság

- A szerver **lefuttatja, amit küldesz neki**, a függőségek telepítő szkriptjeivel együtt. Idegen ágat vagy pull
  requestet csak azután küldd be, hogy elolvastad.
- **Egy szerver egy bizalmi kör.** Minden projekt ugyanazzal a felhasználóval fut, ezért az egyik kártékony függősége
  elolvashatja a többi kódját, átírhatja a tárolt eredményeket, és eléri az otthoni hálózatodat. Amiben kevésbé bízol,
  annak adj másik felhasználót vagy gépet.
- A `checks` felhasználónak ne legyen `sudo` joga, és ne legyen nála semmilyen kulcs vagy jelszó.
- A commit teljes git-előzménye átmegy, tehát az a jelszó is, amelyet egy későbbi commit kivett. A fájlok és a kimenet pár
  nap után törlődnek; a már semmihez nem kellő git-objektumok a heti takarításnál, ha két hétnél régebbiek. A csomagtár
  (`~/gate/pnpm-store`) nem ürül.

## Hogyan működik

A géped SSH-n átküldi a commitot egy közös tárolóba (`~/gate/repo.git`), és sorszámot kér. Amikor sorra kerül, a szerver
kiírja a fájlokat, telepíti a függőségeket, és lefuttatja a parancsot 6 GB-os memóriakorláttal (kis helyen 5 GB, szkripttesztnél 2 GB), alacsony elsőbbséggel.
Nincs állandóan futó szolgáltatás és nincs nyitott port, csak SSH. A részletek a
[`lib/remote-check-run.sh`](lib/remote-check-run.sh) megjegyzéseiben vannak.

Eltávolítás: a szerveren töröld a `~/gate` mappát, a gépeden a `~/.config/hasznoserver` mappát és a `hasznoserver` linket.

## Licenc

MIT. A Haszno név és logó nem része ennek.
