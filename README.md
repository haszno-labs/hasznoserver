# hasznoserver

**Magyar** | [English](README.en.md)

Egy otthoni vagy irodai Linux-gépből olyan szervert csinál, amely a nehéz munkát (típusellenőrzés, build, tesztek)
elvégzi a fejlesztői géped helyett. A [Haszno](https://haszno.com) fejlesztésénél mi is ezt használjuk.

## Miért van

Több AI-ügynök dolgozik egyszerre ugyanazon a gépen, és mindegyik buildel meg tesztel. Pár ilyen egymás mellett
elfogyasztja a memóriát, a gép befagy, a böngésző és a szerkesztő leáll. Felhőben futtatni ugyanezt percre fizetsz.

Egy félretett gép 16 GB memóriával erre elég. Ez a csomag ennyit ad hozzá:

- **Sor.** Bárhány munkamenet kérhet ellenőrzést, egyszerre legfeljebb kettő fut, a második csak ha van elég memória.
- **Csak a commitolt kód megy át**, és abból is csak az, ami a szerveren még nincs meg. A `.env` fájlod nem.
- **Kicsi előre.** Pár tesztfájl vagy egy típusellenőrzés nem vár a hosszú buildek mögött.
- **Nincs kétszer ugyanaz.** Ha ugyanaz a commit ugyanazzal a paranccsal egy napon belül átment, az eredményt kapod vissza.
- **Új commit leváltja a régit.** Ugyanannak az ágnak a régebbi ellenőrzése leáll, és a következő indul.
- **Ami elakad, leáll.** Öt perc haladás nélkül vagy 90 perc összesen: vége, jön a következő.
- **Eldobható Postgres** a teszteknek (`--db`), a memóriában, minden futáshoz új.

## Ami kell

- **Szerver:** Linux systemd-vel (Ubuntun próbálva), Node 20 vagy újabb, git, legalább 8 GB memória (16 ajánlott),
  25 GB szabad hely.
- **A te géped:** Linux, bash, git, Node, ssh. (macOS-en nem próbáltuk.)
- **A projekt:** git, `pnpm-lock.yaml` vagy `package-lock.json`. Más projektnél a függőségeket a parancsod telepítse.

## Beállítás

**1. Külön felhasználó a szerveren**, `sudo` jog nélkül:

```bash
sudo adduser --disabled-password checks
```

**2. SSH-kulcs.** A géped nyilvános kulcsát (`~/.ssh/id_ed25519.pub`) tedd a szerveren a
`/home/checks/.ssh/authorized_keys` fájlba, majd lépj be egyszer kézzel, hogy a gép ujjlenyomatát elfogadd:
`ssh checks@szerver`. Ha a szerver nem ugyanazon a hálózaton van, egy magánhálózat (például Tailscale) kell hozzá:
az SSH-t ne nyisd ki az internet felé.

**3. A csomag a saját gépedre:**

```bash
git clone https://github.com/haszno-labs/hasznoserver ~/hasznoserver
mkdir -p ~/.local/bin && ln -s ~/hasznoserver/bin/hasznoserver ~/.local/bin/hasznoserver
hasznoserver setup checks@szerver
```

A `setup` megnézi, mi hiányzik, a szerveren a `~/gate` mappába teszi a pnpm-et és a Postgrest, és megjegyzi a szervert.
Rendszergazdai jogot nem kér, és újra is futtatható.

## Használat

A projekted mappájában, commit után:

```bash
hasznoserver check "pnpm run build"
hasznoserver check --db "pnpm exec vitest run test/auth.test.ts"
hasznoserver status
```

A kilépési kód a parancsodé. A **96** azt jelenti, hogy nincs eredmény (a szerver nem elérhető, vagy újabb commit
érkezett): ez nem hibás teszt.

AI-ügynöknek ennyi elég a `CLAUDE.md` vagy `AGENTS.md` fájlba:

```
Build, teszt és típusellenőrzés nem fut ezen a gépen. Commitolj, aztán: hasznoserver check "<parancs>".
A 96-os kilépési kód nem hiba, hanem hiányzó eredmény: kérd újra.
```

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

Utána kérdezhetsz tőle például piaci árakat, kulcsszavakat vagy a boltod termékeit. Parancssorból a
[haszno-cli](https://github.com/haszno-labs/haszno-cli) tudja ugyanezt, például az új rendelések figyelését:
`haszno orders watch --json`. Minden eszköz leírása: [haszno-mcp](https://github.com/haszno-labs/haszno-mcp).

## Biztonság

- A szerver **lefuttatja, amit küldesz neki**, a függőségek telepítő szkriptjeivel együtt. Idegen ágát vagy pull
  requestjét csak azután küldd be, hogy elolvastad.
- A `checks` felhasználónak ne legyen `sudo` joga, és ne legyen nála semmilyen kulcs vagy jelszó.
- A commitolt fájlok és az ellenőrzések kimenete legfeljebb néhány napig, a git-objektumok pár hétig a szerveren
  maradnak a `~/gate` mappában.

## Hogyan működik

A géped SSH-n átküldi a commitot egy közös tárolóba (`~/gate/repo.git`), és sorszámot kér. Amikor sorra kerül, a szerver
kiírja a fájlokat, telepíti a függőségeket, és lefuttatja a parancsot 6 GB-os memóriakorláttal, alacsony elsőbbséggel.
Nincs állandóan futó szolgáltatás és nincs nyitott port, csak SSH. A részletek a
[`lib/remote-check-run.sh`](lib/remote-check-run.sh) megjegyzéseiben vannak.

Eltávolítás: a szerveren töröld a `~/gate` mappát, a gépeden a `~/.config/hasznoserver` mappát és a `hasznoserver` linket.

## Licenc

MIT
