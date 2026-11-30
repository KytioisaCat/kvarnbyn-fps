# Arkitektur & beslutslogg — Försvara Kvarnbyn

Syftet med detta dokument: en ny session (eller människa) ska på fem minuter förstå
*varför* saker ser ut som de gör. Läs CLAUDE.md för arbetsflöden/fällor och TODO.md
för läget — detta är bakgrunden och besluten. **KRAVSPEC.md** är den teknikoberoende
kravbilden (vad Joel önskar sig, oavsett implementation) — utgå från den vid större
omprövningar eller nya planer.

## Vision

Joels barndoms-FPS i Kvarnbyn, Mölndal. **Ledstjärnan är igenkänning** — Joel ska
känna igen sig från barndomen. Det slår allt annat: hellre rätt siluett på fel sätt
än snygg grafik på fel plats. All speltext på svenska. Målbild för en runda: ~5 min.

## Historik i korthet (varför det blev så här)

1. **v1**: OSM-byggnader som färgade lådor + EU-DEM 25 m-terräng → Joel kände inte igen sig.
2. **Satellitvarvet**: Esri-ortofoto draperat + takfärger samplade ur fotot + landmärkesskyltar
   + 1,5× höjdöverdrift. Bättre, men Esri-licensen tillåter inte redistribution.
3. **Lantmäteriet-varvet** (kräver Geotorget-konto + produktbeställning per produkt):
   ortofoto 0,16 m (CC BY 4.0, flygår 2024, vårbilder!) + **1 m LiDAR-terräng**.
   LiDAR:n gav de riktiga murarna/branterna → överdriften sänktes till 1,2×.
4. **Klasskartevarvet**: vårfotot är gråblekt → pixelfärg räcker inte. En offline-byggd
   klasskarta (asfalt/gräs/skog/berg per 2 m-cell) styr nu färgsättning, detaljtexturer
   och vegetation.
5. **Befrielseläget**: vågförsvar ersattes med "fienden håller nästan allt, pusha ut dem".

## Datakällor & licenser

| Data | Källa | Licens | Hämtas med |
|---|---|---|---|
| Byggnader, vägar, murar, skog, parkeringar, POI | OSM Overpass | ODbL | `tools/overpass_query.txt` |
| Ortofoto 0,16 m (2024) | Lantmäteriet STAC (`api.lantmateriet.se/stac-bild/v1`, kollektion `orto-g2-2024`) | CC BY 4.0 | `tools/fetch_ortho_lm.py` |
| Markhöjd 1 m (LiDAR) | Lantmäteriet STAC (`stac-hojd/v1`, grid1m, 4 rutor 639**_32**) | CC0/öppna data | `tools/fetch_lidar.py` |
| three.js r160 | vendorerad | MIT | `public/three.module.js` |

Nedladdning från `dl1.lantmateriet.se` kräver Basic-auth med Joels Geotorget-konto:
`LM_USER`/`LM_PASS` som miljövariabler — **aldrig i chat, repo eller filer**. STAC-METADATA
är öppen utan konto. Historiska ortofoton 1960–1999 finns i samma API (framtida läge).
Attributionsraden i spelets HUD måste behållas.

## Pipeline (tools/, Python-venv i tools/venv)

```
overpass_query.txt ──curl──► osm_raw.json
fetch_ortho_lm.py  ────────► cache/*.tif ─► ortho_full.png (6711×4530) + ortho.jpg (4k)
make_ortho8k.py    ────────► (ur cache) ─► public/ortho.jpg (8192px, 0,26 m/px)
fetch_lidar.py     ────────► cache/*.tif ─► lidar_full.npy (2144×1447, 1 m)
build_classmap.py  ────────► public/classmap.png (1608×1086, 2 m/cell)
build_data2.py     ────────► public/data.js (~9 MB; hus/vägar bär OSM-way-id + husfakta-taggar)
build_flats.py     ────────► public/flats.js (byggda plana ytor + brokedjor med way-id:n)
husfakta_lista.py  ────────► husfakta_kandidater.md (hus att titta på → public/husfakta.js, för hand)
```

Bbox:en är en enda sanning i `tools/bbox.py` (Pass A, 2026-09) — kartan växte +50 % i radie
(Pass B) med oförändrat centrum så alla spelkoordinater är stabila.

- **Allt är lat/lon-linjärt**: spelkoordinat x = (lon−12.026)·59560 m, z = −(lat−57.656)·111320 m.
  Ortho/klasskarta/terräng delar exakt samma mappning → terrängens UV = (x,z) normaliserat.
- `build_data2.py` samplar **takfärg per byggnad** (median över fotavtrycket, mättnadsboostad
  eftersom vårfotot är blekt) och genererar terränggrid (2 m ur LiDAR), vägar, murar,
  vatten (endast SLUTNA ringar!), landmärken, capture points.
- `build_classmap.py` klassar mark ur foto (färg + **textur/knottrighet**), LiDAR
  (lutning + lokal prominens = berg i dagen) och OSM (väg/parkering/skog/hus-närhet).
  Kodning i PNG: R=asfalt, G=gräs, B=skog, **svart=berg (residual i shadern)** —
  medvetet RGB utan alfakanal (canvas-compositing förstör alfapackade klasser).

## Runtime-arkitektur (public/game.js, ~2 800 rader, en fil med avsikt)

Tre höjdfunktioner — använd rätt:
- `heightAt` = LiDAR-terräng × **EXAG 1,2** med åfåran nedskuren (~2 m under vattenytan)
- `origHeightAt` = före nedskärningen (broar, vattenyta, stödmursgenerering refererar hit)
- `groundInfoAt` = `heightAt` + vägdäck ovanpå (broar är gångbara!) + "står jag på väg"

Bärande delsystem och deras beslut:
- **Rendering**: allt statiskt merge:as till få draw calls (väggar/tak/vägar/murar/vatten);
  träd/lyktor/bilar/tuvor är InstancedMesh. Terrängen är **MeshBasicMaterial** —
  flygfotot har verklighetens ljus inbakat; Lambert ovanpå blev överexponerat blåstick.
- **Splat-shader** (onBeforeCompile på terrängmaterialet): klasskartan väljer markmaterial
  och **färgtonar fotot per klass på alla avstånd** (skog → mättad grönska osv).
  Närfältet (<30 m, uttonat till 110 m) ÄGS av 512px-detaljtexturerna (procedurell canvas:
  gräs/asfalt/skogsbotten/granit) — fotot bidrar där med *ljus* men bara 35 % färg
  (vårfotot är gråblekt och smetar annars över kulörerna). Bakat per-vertex-terrängljus
  (`aGround.x`) ger relief, branthet (`aGround.y`) blandar in berg i slänter, makrobrus
  på 45 m-skalan dödar tiling. Kvällsläget dämpar detaljfältet via uniform `uNight`
  (sätts i `applyNightMode` — Basic-materialets färgtint räcker inte då detaljfältet
  har eget golv).
- **Byggda plana ytor** (`public/flats.js`, extraherad ur OSM: parkeringar/planer/
  lekplatser/torg): terrängen **plattas vid load** med minsta-kvadrat-plan per polygon
  (gradient klämd till 8 %, 3,5 m feather-kant) FÖRE origElev-kopian så båda höjdgriddar
  delar plan mark. Ytmeshar ovanpå (+0,08 m): asfalt med genererade **P-rutelinjer**
  (orienterade via minAreaRect, klippta mot polygonen), grus på planer, smågatsten på
  torg. Principen: **människobyggt = platt, natur = gropig** — LiDAR-brus × EXAG gav
  annars 10–30 cm gropar på asfalt (uppmätt), ögat avslöjar det direkt. OBS: OSM-ringar
  har blandad vridriktning — trianglarnas front tvingas uppåt per triangel, annars
  flippar DoubleSide-normalen och ytan blir svart. Tuvor/stenar cullas via `flatAt`
  (spatial hash), som också ger full gångfart på hårdgjorda ytor.
- **Kollision/sikt**: ingen triangel-raycast. Kulor/LOS = analytisk ray-march
  (`pointBlocked`) mot polygon/segment/cirkel-hashar (`bldHash`/`wallHash`/`obstHash`,
  cellstorlek `CELL=24`). Skogsceller ackumulerar "lövdjup" — sikt blockeras efter ~14 m.
  **Nya hinder måste in i rätt hash**, annars går kulor igenom.
- **Tak**: alla tak bär spelaren. Platta = topY; sadeltak = interpolerad höjd nock→takfot
  (`roofYAt`); 0,6 m step-up-assist vid kanter. Sadeltaksinfo sparas per byggnad (`gable`).
- **Husfakta** (2026-09-10): hur enskilda hus SER UT ligger som data, inte kod. Två källor slås
  ihop per hus i `factsFor`: OSM-taggar ur data.js (`lv` våningar, `col` kulör, `rs` takform,
  `mat` material, `addr`) och `public/husfakta.js` (handförfattat, nyckel `w<OSM-id>` eller adress;
  fält farg/vaningar/hojd/tak/takfarg/material/skylt/kommentar/kalla). Arbetssättet är KRAVSPEC
  §4:s: **titta** på foton/Street View som referens och beskriv i ord — aldrig pixlar in i
  spelet. `tools/husfakta_lista.py` genererar kandidatlistan med länkar. Svenska färgnamn och
  CSS-namn stöds; OSM:s skrikiga namn ('yellow') dämpas i HSL. Tegel är tredje fasadmaterial.
  `skylt` blir en textplatta på fasaden som vetter mot närmaste gata (roadHash-probe 3 m ut).
- **Byggnader**: nästan-rektangulära fotavtryck snappas till minsta omslutande rektangel
  (fyller ≥68 %); småhus < 350 m² får träpanel, större slät puts (två fasadtexturer);
  vita kulörer (Joels fakta: Kvarnbyn är vita trä-/putshus); ~hälften av småhusen i
  kärnan (x 60–340, z −200–80) sänks till 1 våning (seedat på position = stabilt).
- **Murar**: OSM-barriärer + **procedurella stödmurar** ur väg×terräng-tvärlutning
  (diff >1,35 m vid vägkant) + räcken där marken störtar (>2,2 m, hoppbara).
- **Broar** (v2, 2026-09-10): OSM `bridge=yes`-ways kedjas i `tools/build_flats.py` (namn+klass
  via delade ändnoder) till spann med **linjärt däck landfäste→landfäste** och **OSM-way-id:n**.
  Vägar kopplas till SIN kedja via way-id (`bridgeByWay`) — v1 matchade på närhet + riktning,
  och då stal viadukten höjd åt gångbron intill medan gatan under ibland kastades upp.
  Knutpunkter **mellan** broar (ändpunkt som ligger på en annan kedjas däck: ramp ↔ rondellen
  uppe på Mölndals bro, cykelbana som ansluter mitt på viadukten) tar **grannens faktiska
  däckhöjd där** — vid rampens landfäste är det marken, uppe på viadukten är det däcket. Bara
  kedjor som bevisligen är **viadukter** (korsar en annan väg som inte själv är bro/tunnel, en
  bit in på spannet) får delta i knutlyft; rondellen (sluten slinga utan landfästen) **seedas**
  till mark + 6 m och ramperna hämtar sin topp därifrån (tre varv). v2.0 lade alltid på +6 m i
  varje knut → små gångbroar över ån och stigar vid brofästena svävade i luften utan ramp
  ("sticker upp i ingenting", Joel 2026-09-10). **Branta "broar" (>25 %) släpps** helt — det är
  trappor/ramper på en bergssida taggade bridge; ett linjärt däck blev ett 26 m högt torn vid
  (−168,−199). Inre brytpunkter på en bredare parallell kedjas däck snappar till den (ramp upp,
  gemensam nivå, ramp ner); lutningsspärr 10 % bara för viadukter med bilväg (högst 8 m lyft).
  Däcket är facit på bron, marken får bara lyfta banan de sista 12 m mot ett riktigt landfäste.
  **Verifiera alltid från luften och från vägbanan** (`__aerial`/`__onRoad`-hjälpare i sessions-
  loggen; `window.__THREE` finns för raycast) — en provkamera som råkar stå inne i ett hus ser
  en jättevägg och lurar en att jaga brofel som inte finns. Rendering:
  **sammanhängande däckband** med gering (v1:s per-segment-lådor med överlapp skar i varandra),
  räcken som `guard_rail`-murar bara på fria kanter (körbana + gångbana på samma bro får inget
  räcke emellan). `groundInfoAt(x,z,refY)` ger däcket bara till den som är uppe på det — man kan
  gå under. Otaggade broar: heuristik där vägbana >0,9 m över mark **och <22 m från ån**.
  **Mätmetod**: proben går 1 m-steg längs alla vägar/kedjor med refY-spårning via
  `__game.groundInfoAt` och räknar höjdhopp >45 cm — 4 716 → 842 av 203 000 steg. Kör den igen
  vid ändringar i vägar/broar/terräng (koden ligger i sessionsloggen 2026-09-10; ~40 rader JS).
- **Gångyta = ritad bana**: `roadSegs.ya/yb` använder samma tvärsnitts-max som ribbon-renderingen
  (med tak 1,2 m så kanten alltid är klivbar) — förr mättes gångytan i mittlinjen och fötterna
  sjönk upp till 2,8 m ner i asfalten på tvärlutande gator (4 % av segmenten >40 cm).
  `groundInfoAt` tar dessutom **närmaste segment per väg**: grannsegment längs samma lutande gata
  gav (klämd projektion mot sin bortre ände) 1–1,5 m-hopp.
- **Vägrendering**: polylinjer förtätas till 3,5 m-segment och varje tvärsnitt tar
  **max över bredden** (plan i tvärled, som riktiga vägar) — annars stack terrängbulor
  mitt på långa OSM-segment upp genom vägbanan ("grön jord i gatan").
- **Rörelse**: branthetsspärr med **1,6 m lookahead** (aldrig per frame-steg — brus),
  spärr 0,60 / tung klättring 0,38, vägar/trappor alltid gångbara (Royens trappor är
  0,61 längs linjen!), kravla fritt i/vid åfåran. Vägfart 1,0 / terräng 0,8 / skog 0,5 /
  vatten 0,35 + ström som drar nedströms + skada i vitvatten. Crouch = håll C (bryter LOS
  bakom cover). Rakethopp: Space i luften, håll för mer kraft (tap ~3 m, full ~12 m).
- **AI**: vägnätsgraf + A*; fiender skjuter under framryckning, strafe:ar i närstrid.
  Fastna-detektorn (ingen förflyttning på 1,6 s) triggar en **flyktmanöver** (`planEscape`):
  proba sidled/bakåt mot `insideAnyBuilding`, gå åt fritt håll ~1 s (eskalerar vid
  upprepning), räkna sen om vägen från den nya positionen — waypoint-hopp räckte inte
  när soldater klämdes i inre hörn mellan två hus. **Soldatmodellerna är byggda med ansiktet åt −Z** →
  yaw = `atan2(-dx, -dz)` — `lookAt` pekar +Z och blir 180° fel!
- **Spawns**: LOS + avståndsgate (aldrig <60 m eller i spelarens synfält) över tre
  infallsvägar (Forsebron, syd, öst).
- **Kartor**: minikartan är zoombar (60–420 m radie; scrollhjul, +/− via `e.key` så svenskt
  tangentbord fungerar, tryck på kartan på mobil; sparas i localStorage) med skalstock; taktiska
  kartan zoomar 1–4,5× som ett utsnitt centrerat på spelaren, klämt mot kartkanten.
- **Input**: desktop = pointer lock + WASD/mus; pekskärm (detekteras med `pointer: coarse`,
  tvingas med `#touch`/`#desktop` i URL:en) = DOM-touchkontroller: analog spak (full
  utstyrning = sprint, liten = smyg), sikt-drag på fri yta (första touchen utanför
  kontrollerna), HUKA är **växlande** (håll-knapp funkar inte med två tummar upptagna),
  hoppknappen återanvänder raketlogiken (`tryRocket`). Vid start: fullskärm +
  landskapslås i stället för pointer lock. DPR-tak 1,5 på mobil (fillrate-gräns).

## Gameplay-design (befrielseläget, beslutat 2026-07-09)

- Start: fienden äger **A Gamla Torget, B Roten M, C Royens trappor** + ~36 man på
  kartan; spelaren har bara **D Basen** (spawnplatsen, Görjelycksgatans topp).
  Basen faller = förlust. Alla zoner återtagna + alla nedkämpade = seger.
- Fiender har roller: ~55 % **garnison** (tilldelas slumpad egen zon, vandrar dit och
  bemannar — ger rörelse över kartan), resten **anfallare** mot närmaste icke-egna zon.
- Fienden får förstärkningar (3 grupper à 6) **endast medan de håller zoner**
  ("försörjningslinjer") → att ta zoner har strategiskt värde.
- Allierade (9 st): 3 **basvakter** + 6 **anfallare** som pushar närmaste fiendezon,
  kan själva ta zoner, strosar kring sina positioner; stupade ersätts från basen var 45 s.
- Zonlogik: fiender i zon utan försvarare → progress upp; egna i zon utan fiender → ned.
  Hotlogik driver skärmkantspil + larm + minimap-ping (allt pekar på samma zon).
- Balansmått: total fiendebudget ~54; simulerad "realistisk spelare" (1 kill/5 s +
  allierade) klarar rundan på ~3,5–5 min. Testrigg: se CLAUDE.md (debughookarna).

## Datorversionens soldat- och tillgångspipeline (2026-10-30)

`v2/kvarnbyn/rebuild.sh` bygger även `blender/build_ak5.py` och `build_soldier.py` före
Godot-import. Quaternius SWAT-källan (3,37 MB, CC0) och licens/hash versionshanteras;
genererade GLB-filer och Mac-appen förblir lokala. Tvåhandsfattning bakas offline i Blender.
`soldier_visual.gd` väljer klipp utifrån verklig lokal rörelse och följer huvudbenet med
huvudträffzonen. Samma egenbyggda Ak 5 används i spelarens vy och på soldaten.

`soldier_tactics.gd` använder vägnätet för långa sträckor och lågfreventa beslut om korta
flank-/skyddsförflyttningar. Golvprover och kapselsvep prövar kandidaterna mot faktisk
kollisionsgeometri. Målet koms ihåg kort efter tappad sikt; inget exakt följande genom väggar.
Varje skott kräver både aktuell huvud- och mynningssikt. Lite högre fiendetryck styrs via
`enemy_fire_interval_scale`/`enemy_accuracy_scale` i `site.py` → `game.json`.

Det återkopplade torgunderlaget använder uttryckliga graderingskanter i meshen, ankarhöjder
från triangulerad befintlig mark och exakt terrängklippning. Detta pass omfattar förgården och
tre planteringsöar; den grövre nordbanksytan behöver eget platsprov. Höjder/konturer är
uppskattade, medan förekomst av stenläggning och tre unga träd är visuellt observerad.

**Importfälla:** MultiMesh-data från en headless import kan tappa GPU-buffertens placeringar.
Importören sparar därför även CPU-transformer på noden; runtime återställer bufferten en gång.
`configure_import.gd` rensar bara världens genererade scen-cache så pass två verkligen kör det
aktuella importskriptet. `verify_trees.gd` kontrollerar de sparade placeringarna, och nativebilden
måste också visa grönskan. Tidiga FPS-mätningar utan synliga träd ersattes med ett nytt prov.

Miljöljuden i Godot använder två fältinspelningar som loopar. site.py exporterar vattnets höjdprofiler och trädpositioner till nature_audio.json. Forsbruset följer avstånd och lokalt fall, lövsuset avståndet till närmaste trädkrona.

Alla agentkörda Godot-prov ska vara ljudlösa (`--audio-driver Dummy` och mutad masterbuss).
Vanlig manuell spelstart har ljud. Provflaggorna capture/bot/probe/walktest mutar automatiskt.

## Platsprov Roten M 29 (2026-10-31)

`reference/roten-m/OBSERVATIONER.md` skiljer faktisk bildgranskning från uppskattade mått.
Street View augusti 2024 och publik exteriör visar låga sammanbyggda vita trähus, små
gårdsnivåer, naturligt berg och låg stenbäddkant. DTM:s nivåskillnad vid M31 bevisar ingen
stödmur; den byggs först efter egen visuell kontroll. M30/M31 är fortsatt osäkra kontexthus.

`house.json` → `interpret.py` → `blender/roten.py` ersätter M29:s gamla automatiska
tvåvånings-/valmningstolkning. OSM-fotavtrycket behålls; takdelning, höjder och dolda
fasader är uppskattade. Inga referensfoton används som material i spelet.

`roten_ground.py` ger disjunkta sten/grus/gräs/bergytor. Anslutningar förankras i befintliga
färdiga gångtrianglar inklusive respektive ytlyft. En lokal viktad planförlängning undviker
höjdknäcken när närmaste kant växlar mellan Royens gata och Roten M. Gamla gatu-, vatten-
och brotrianglar ändras inte. OSM:s `surface=sett` styr ett lokalt materialval i Blender.
Nya ytor klipper terrängen exakt och deras ytterkanter fylls som slutna markvolymer.
Kantfyllningarna är byggteknisk tolkning, inte fler visuellt belagda murar.

Små trädgårdsformer trianguleras med **0,4 m** celler: världens vanliga 2 m-nät tappade
upp till 31 cm av bergens/terrassernas form i faktisk Godot-geometri. Tre synliga steg har
en sammanhängande kollisionsramp; bild-/gångytans avsiktliga skillnad är högst ett steg.
`verify_roten.gd` provar den importerade världen med riktiga golvstrålar, spelarkapseln,
öppen grind och staketstopp; `qa_roten_ground.py` jämför Blender-mesharnas bild-/gångytor.

## Sammanhängande Stalleliden (2026-11-01)

`reference/stalliden/OBSERVATIONER.md` dokumenterar faktiskt granskad Street View för
M30 och fotografens trapp-/M25-bilder från 2017. M30 får stående vit panel, ockrafoder,
rödbruna detaljer och liten vindruta; höjderna förblir antagna. M31 får ursprunglig
OSM-kontur med klippt antaget sadeltak, men ingen ny påstått verifierad fasad eller hög mur.

`stalliden.py` författar hela vägen från Roten M till Norra Forsåkersgatan som en
sammanhängande färdig höjdprofil. Ankare tas från gamla triangulerade färdiga gångytor,
inklusive deras respektive ytlyft; nya callbacks har **lift 0**. Två gamla generiska
trappor och deras räcken ersätts. Vilplan delar 16 korta lopp; synliga steg följer
osynliga kollisionsramper med högst ett stegs avvikelse. `stairkit.py` bygger även riktiga
tunna slutna räckeskolliderare. Terrängklippning och 0,3 m trianglar med mjuka marginaler
hindrar gamla grova grästrianglar från att skära igenom stegen.

Originalbandet undantar uttryckligen parallellstigen och körbanan vid trappfoten.
En kort uppskattad fotgängarlänk kopplar trappans botten till gatans nät; noden förs in
även i soldaternas graf. Ingen tidigare körbana tas bort. `stalliden_garden.py` ger
gräs, fem träd, 42 buskgrupper och en kort uppskattad mur/plank på den visuellt belagda
norra tomten. Tekniska kantfyllningar märks separat från observerade murmotiv.

`world_meta.stalliden_ground_checks` körs med samma riktiga kapselprov som M29 via
`verify_roten.gd --check-key=stalliden_ground_checks`. Båda hela 112 m-banorna, punktprov,
räckesstopp och fri passage är obligatoriska i `rebuild.sh`. `reference/stalliden/qa-export.py`
provar dessutom transformerade GLB-trianglar. Slutbilder tas med release-appens vanliga
`--view/--capture`-flaggor; `--script` ignoreras av release-mallen och är bara för editorn.
Se `RESULTAT-STALLELIDEN.md` för omfattning och återstående husarbete.

## M25:s hus och entré (2026-11-02)

M25 (`w92332157`) får en egen författad modell i `blender/stalleliden_houses.py`,
styrd av `reference/stalleliden-hus/m25.json`. Faktiskt granskade originalfoton från
2017 visar en full våning med vind, blek stående panel, gavelns fönster/halvrunda
ventil, sydkupa, grå plåt och rött tegeltak. Originalets L-kontur används; den gamla
rektangeln och påhittade dörren mitt i västgaveln tas bort. Exakt takdelning, alla
mått, dolda fasader och golvraw 33,10 m är uppskattade. Den egna grå grunden följer
lokal mark och använder oregelbundna stenytor med befintlig CC0-normaltextur.

`pipeline/m25_ground.py` kopplar ett redan byggt plant vilplan till dörren i
L-hörnet: 0,68 m hals, cirka 0,85 m gång, 1,60 m dörrplan och en liten uppförsskärning.
Det är en uppskattad fungerande anslutning, inte en uppmätt historisk gårdsplan.
Fotots separata lilla steg-/rampmotiv vid gaveln har osäker riktning/slutpunkt och
byggs inte ännu. Huvudtrappans profiler, ytor, räcke och gamla vilplan är oförändrade.
Nya ytor har färdig raw-höjd/lift0, exakt terrängklipp och 0,20 m trianglar. Ett
höjdutjämnat gräsband låter uppförsterrängen möta fasaden. Intill gångens kanter
ger 0,55 m skuldra + 1,85 m övergång en mjukare bank än första bildprovets branta
gräsränna; slutna tekniska kanter är
inte nya visuellt belagda stödmurar. Gången kopplas till befintligt AI-vägnät.

`paved_eye` måste låta en uttryckligen ägd M25-gångyta sänka kameran under tidigare
DTM. Att alltid ta max av gammal mark och ny gång gav en svävande entrékamera.
Tre startvyer visar gavel, gårdssida och entrégång. Gavelns uppskattade öppna markyta
hålls fri från slumpad vegetation; träd har större fasadavstånd och buskproxyerna
får rimligare låga proportioner. Planteringspositioner/artval är fortfarande antagna.

`rebuild.sh` kräver både `qa-export.py --area m25` (synliga/kolliderande trianglar och
ursprunglig L-kontur) och `verify_roten.gd --check-key=m25_ground_checks` (riktig kapsel
fram/tillbaka, dörrstopp och fri passage) före export. M24 och M31:s skymda fasader
är fortsatt obekräftade; personkataloger och en felriktad Maps-vy är inte fasadbevis.
Referensfoton används bara för observationer och följer inte med spelet.

## Norra åbanken och spelkarta (2026-11-02)

”Nordbanken” i äldre backlogg avser åns norra bank vid Kvarnbygatan, inte bankkontor.
`reference/nordbanken/OBSERVATIONER.md` bygger på två faktiskt granskade Maps-vyer
från maj2026. OSMw34930250 säger `surface=asphalt` men `path` ritades generellt som
stig. `north_bank_ground.py` ger ett avgränsat80m-stråk:2,8m cykel-/gångasfalt,
1,2m gångsten,0,9m stenremsa och anslutande förplats. Alla mått/kurvor är uppskattade;
hela gamla1658m²-skissen aktiveras inte. Vattenintagets bassänger och exakta räckes-
linjer är delvis otillräckligt modellerade och lämnas till separat platsprov.

Nya ytor har färdig raw-höjd/lift0. Referensen för Kvarnbygatans längsprofil samplas
bara på dess riktiga mittlinje; ändarna möter gamla färdiga gångtrianglar över6m.
Förplatsen möter den faktiska gamla trottoargeometrin och dess golvtrianglar. Ett
antaget konstant5,08m tväravstånd föll utanför trottoaren i västkorsningen och gav en
14cm knivtriangel; dedikerad trottoarreferens löste den. Separat importerade meshar
kan få en mikroskopisk ändfog efter avrundning. En4cm bred synlig/kolliderande
överlappning2mm över golvet stänger fogen utan att flytta testpunkten. Huvudgatans
asfalt, vatten, broar, gamla torg-/Roten-/Stalleliden-ytor bevaras. Vanlig lokal
urban-konformering ändrar också en smal terrängmarginal. `north_bank_details.py`
lägger egna cykel-/pilmarkeringar1cm över faktisk ny asfalt, aldrig över rå DTM.

`map_image.py` körs efter site.py och skapar en2400×1867-karta ur faktiska gångytor,
byggda huskonturer, klasskarta och LiDAR-skuggning. Ingen extern kartbild används.
`map.json` anger samma900×700m koordinatgräns som världen och inputhashar; genererad
PNG är lokal och gitignorerad. `tactical_map.gd` ritar en statisk textur och dynamiska
markörer: spelare/riktning, zonägare och allierade. Norr är uppåt, X öster/Z söder;
riktningen följer `(-sin(yaw),-cos(yaw))`. Ingen information om osedda fiender används.

`world.gd` äger M/Esc och pausen. Stor karta pausar den riktiga spelvärlden och
återställer tidigare musläge vid stängning. M tar inte över pausmeny eller slutskärm.
Liten karta döljs bakom dessa. Export använder en uttrycklig resurslista: kart-PNG
måste finnas i `export_files` och kart-JSON i `include_filter`. Första nativeprovet
hittade att dessa saknades trots gröna editorprov; `--map-export-check` körs nu i
själva release-appen i återbyggnaden. `verify_map.gd` provar kartkomponenten och
`verify_map_world.gd` verkliga tangenthändelser, paus, zonbyte och spelavslut.

## Kartans schematiska frontläge (2026-11-04)

`map_front.gd` delar zonernas närhet efter närmaste zon, högst125m från dess
centrum. Röd/blå ton följer ägaren; streckad gräns visas mellan motsatta ägare.
Det är schematiskt zonläge, inte soldaternas verkliga territoriella kontroll.
Okända områden längre bort lämnas neutrala. Konvexa celler klipps mot kartans
världsgräns och utsnitt; fronten beräknas endast vid ändrade zoner/ägare.
Spelarrörelse, allierade och fiendepositioner ändrar inte denna geometri.

Kartans API tar endast zoner, allierade, spelarens läge och en bool för återstående
förstärkningar. De fyra fasta infallspunkterna kommer från game.cfg vid setup.
Korta pilar pekar mot närmaste fiendezon och betecknar möjliga förstärkningshåll;
de är varken faktisk vald spawn, AI-väg eller upptäckta fiendeförband. Pilarna
släcks vid slut på förstärkningsbudgeten och när alla zoner är egna. Befintliga
soldater påverkas inte. En egen bas som är contested med enemies_in>0 får gul
varning i kartans huvudrad, samma villkor som HUD-målet.

`verify_front.gd` testar geometrins klippning och den riktiga importerade världen:
ägarbyte, basanfall, uttömd/återställd budget, återtagna zoner och att flyttad fiende
inte ändrar kartan. Nativebilder använder kontrollerade zonägare, inte en påstådd
spelomgång. Minikartans provkamera sätts på en riktig golvray. Återbyggnadens nya
`--front-export-check` provar även koden i release-appen. Ingen värld, AI, balans
eller karttextur ändras i denna kartleverans.

## Forsens visuella flöde (2026-11-02)

`site.py` exporterar de befintliga utjämnade, nedströmsordnade vattenprofilerna
som river_flow_profiles utan att ändra några gamla mark-/vattenvärden.
`river_flow.py` skapar ett eget512² RGB-datafält över samma900×700m som världen:
RG är normaliserad X/Z-tangent, B en mjuk skumproxy från fall över cirka8m.
Noll lutning behåller linjens riktning. Varken riktning på helt plana sträckor,
flödeshastighet eller vattenföring är uppmätt hydrodynamik.

`river_water.gd` läser fält/metadata och delar ett ShaderMaterial mellan världens
20 vattenytor. Datafältet har ingen sRGB-konvertering, ingen mipmapping och ingen
förlustkomprimering; configure_import stänger av automatisk 3D-komprimering.
Materialet samplar `(world_xz-bounds.xy)/(bounds.zw-bounds.xy)` och normaliserar RG.
Skum ändrar färg, råhet och krusning inom befintlig vattenmesh, utan alpha-pass,
nya partiklar, ljus, kolliderare eller vertexförflyttning.

Ett obegränsat TIME×riktningsfält och roterade globala koordinater gav långa
konturlinjer vid krökar i nativeprovet. Två korta nedströmsförflyttningar i global
X/Z med fasförskjuten övertoning håller deformationen begränsad. Normal körning
använder TIME; flow_time kan hålla en fas i nativeinspektionen. Kväll/kvalitetsbyte
behåller material/fält. Se `RESULTAT-FORS.md` för bilder,22 riktiga materialprov,
bevarad geometri och den nya release-grinden `--water-export-check`.

PNG måste uttryckligen ingå i export_files och JSON i include_filter, som kartan.
All ny storlek är ett49KB eget datafält; inga nya bild-/modellnedladdningar.
Vattenintagets riktiga konturer/räcken och det rundade tegelhuset är ett separat
framtida platsprov. Nivåskillnaden dit får inte döljas med en gissad stor fyllnad.

## Målvisning i datorversionen (2026-11-02)

`hud.gd` läser verkliga zonägare och basens `contested`/`enemies_in` från
GameManager. En egen bas med pågående fiendeanfall prioriteras som Försvara;
annars väljs första fiendeägda området i C→B→A-ordning. Alla egna områden med
kvarvarande fiender ger en riktningslös rensningsuppmaning. Målvisningen läser
aldrig fiendernas positioner. Ingen AI- eller balansändring ingår.

Avstånd och pil använder X/Z-planet och spelarens yaw. Pilen är en direkt bäring,
inte nav-grafens vägvisning. En kort skuggad textrad under zonerna håller siktytan
öppen; aktiv basvarning är varmt gul. Promenad, inaktiv/död spelare och avslutad
omgång döljer visningen. `verify_objective.gd` använder den riktiga importerade
världen, GameManager och HUD; målbyten, basvillkor, kardinalriktningar och dold
visning är en obligatorisk grind i `rebuild.sh`. Se `RESULTAT-MALVISNING.md`.

## Valbart kvällsljus (2026-11-01)

`lighting.gd` bygger Eftermiddag (tidigare HDR-himmel och sol) eller Kväll (egen
procedurhimmel, varm sol 12° över horisonten och ljusare himmelsfyllnad för läsbara
trappskuggor). Ingen ny bake, bildtextur eller geometri. Profilen är konstnärlig, inte
datum-/astronomiskt beräknad. `world.gd` kopplar start-/pausmenyns ljusval och bevarar
profilens ljus vid kvalitetsbyte. Det äldre bakade scenalternativet har fast dagsljus.

`street_lights.gd` återanvänder åtta spotljus för de närmaste lyktorna inom 60 m; alla
har skuggor i normal bildkvalitet. Lägre belastning: fyra ljus, två skuggor. Enbart
lyktglasens gemensamma material får emission; dagsläget återställer originalmaterialet.
Långt bort syns glöd utan full lokal ljuspool. Ljuskällorna ligger vid befintliga
modellarmsglas, inte stolpcentrum (metadata i `build_world.py` rättad). De 216 lyktornas
ursprungliga 32 m-utplacering är procedurmässig uppskattning, inte en platsinventering.

SDFGI:s himmelsläsning måste finnas kvar: enbart ändrad ambientfärg räddade inte de
mörka skuggorna i nativeprovet. Slutprofilens ljus från himlen ger fyllnad; den enklare
bildinställningen har separat konstant omgivningsljus. AI-sikt och övriga spelregler
ändras inte. `verify_lighting.gd` provar verkliga menysignaler, återställning, poolens
områdesbyte och kvalitetsbyte. `verify_soldiers.gd --world --at-view=torget` kan mäta
samma stridssituation med `--lighting=day/evening`. Se `RESULTAT-KVALL.md` för mätning,
nativebilder och återstående igenkänningsarbete.

## Viktiga beslut & motiv (kronologiskt urval)

| Beslut | Motiv |
|---|---|
| Three.js utan byggsteg, allt i en game.js | Iterationstakt slår struktur för ett hobbyprojekt; deploy = statiska filer |
| Stanna i Three.js (inte UE5/Unity/Arma) tills vidare | Utvärderat: UE5+Cesium är rätt väg OM projektet växer; iterationstakten här är oslagbar. Datapipelinen återanvänds vid byte |
| **2026-10-21: v2 = ny kod i samma repo** (`v2/`, Three.js+TS+Vite), v1 fryst i `public/` | "Ser verkligt ut" är hela arkitekturen (PBR, IBL, skuggor, asset-format), inte en renderare att byta i game.js. Nytt repo förkastat: pipeline, kalibreringar, husfakta, beslutslogg och v1 som facit bor här. Webben valt framför UE5/Godot: Joel spelar från länk på telefonen utan nedladdningar (mätt uppkoppling), telefonen är test-GPU:n. Plan: `v2/PLAN.md` |
| **2026-10-29: Spelet = Godot-datorapp i `v2/kvarnbyn/`** (Fas A värld + Fas B spel) | Joel godkände PoC-grafiken och sa att ett FPS ska spelas med mus och tangentbord på dator. Forward+ med realtids-GI (SDFGI) i stället för ljusbake. Fiender/allierade följer vägnätsgrafen (AStar3D ur OSM) som i v1; v1 facit för funktioner, inte för känsla. Fiendens erövringstakt halverad mot v1 (basen föll på < 5 s). Soldater > 90 m bort utan kollisionsfysik (fysiken tog 9 ms/steg) |
| **2026-10-22: Omstart — v2:s skelett underkänt** | Fyra försök (v1, v2-terräng, v2-vägnät, v2-flats) ritade rådata direkt och såg "fruktansvärt" ut för Joel. Diagnos: vi ritar data i stället för att bygga en värld av tillgångar; handskriven motor; punktmolnet oanvänt. Ny väg i `OMSTART.md`: tolka → bygg med riktiga verktyg → spela; motorval Unity/webb eller Unreal/PC öppet |
| **2026-10-21: v2 bygger banan som geometri offline (`tools/v2model/`), inte som draperingar i webbläsaren** | Joels krav: CoD-look ur dåliga data = konstruerad geometri (plana ytor, kantsten, riktiga broar), inte foto på brusigt höjdfält. v1:s broar blev aldrig rätt eftersom varje objekt lappades för sig i game.js. v2: vägnät som graf, EN global profil-lösning med villkor (fri höjd, jämnhet över noder, markband), terrängen räknas om mot vägarna, mätgrindar stoppar bygget. Bevis på Mölndals bro + torget samma kväll, alla grindar gröna (`v2/docs/bevis-torget-2026-10-21/`). Splats/fotogrammetri lagda på is: inga fångster att utgå från |
| **2026-10-21: v2 byggs lokalt, inte i molnet** | Claude Code cloud-sessioner provades (miljö + setup-script klara) men Consats Claude-org saknar GitHub-connectorn och den kan inte aktiveras. Källdata (`tools/lidar_1m.png`, `tools/osm_raw.json`) förblir committade så pipelinen går i vilken klon som helst utan Lantmäteriet-konto |
| LiDAR-griden committad som 16-bit PNG + OSM-råfil committad | Molnsessioner klonar bara git; 2,7 GB Lantmäteriet-cache finns bara lokalt. 1 cm-kvantisering (4,9 MB) räcker för allt utom fetch_* |
| Esri-ortofoto ersatt med Lantmäteriet | Esris villkor förbjuder redistribution av bakade tiles; LM är CC BY 4.0 och skarpare |
| Terräng MeshBasic (oskuggad) | Fotot har ljuset inbakat; scenljus ovanpå blev blekt/blått |
| Klasskarta offline i pipeline (inte runtime-klassning) | Vårfotots färger kräver flera signaler (textur, LiDAR-lutning, OSM); tungt att göra i JS varje load |
| Berg = svart/residual i klasskartans RGB | Alfakanal förstörs av canvas-premultiply vid drawImage |
| Vatten: endast slutna OSM-ringar blir ytor | Öppna strandlinjer triangulerades till jättepolygon över halva kartan (dyr bugg) |
| data.js som JSON (~4 MB) i stället för binärt | Enkelhet; Pages gzip:ar till ~1 MB; parse < 200 ms |
| Cache-bust med `?v=N` på data.js/game.js/ortho/classmap | Webbläsare + Pages cachar aggressivt; N bumpas vid VARJE ändring av filerna |
| Fysik "fuskar" (ray-march, cylinderhinder, ingen fysikmotor) | Räcker för känslan; 55 fiender + 15 000 träd på ~1 ms/frame |
| Touchkontroller som DOM-element (inte ritade i canvas) | CSS sköter layout/safe-areas/media queries gratis; touch-targets får egna event utan hit-testning i JS |
| Människobyggt = platt, natur = gropig (flats plattas i runtime, inte pipeline) | Ögat avslöjar vågig asfalt direkt men förlåter gropigt gräs; runtime-plattning ur flats.js slipper pipeline-körning och håller data.js orörd |
| Närfältet ägs av detaljtexturer, fotot ger bara ljus + 35 % färg | Vårfotot är gråblekt — full fotomultiplikation smetade grått över gräsgrönskan; luminansen behåller ändå skuggor/solfläckar och kvällstonen |
| Väg↔bro via OSM-way-id, inte närhet | Närhetsmatchning lät viadukten stjäla höjd åt gångbron intill (4–5 m-klippor uppmätta); id:n är exakta och gratis ur samma OSM-data |
| Broknutar tar grannens däckhöjd; bara rondellen seedas mark + 6 m; branta broar släpps | +6 m i alla knutar (v2.0) fick gångbroar att sväva; grannens faktiska höjd är marken vid landfästen och däcket på viadukten. DTM:en under rondellen är gatan nedanför → 6 m ≈ fri höjd + däck |
| Gångyta = ritad vägbana, närmaste segment per väg | Det ögat ser ska bära fötterna; max över alla grannsegment gav klämda höjder från bortre ändar |
| Husfakta som data (husfakta.js + OSM-taggar) | Igenkänning kräver att enskilda hus kan rättas mot verkligheten, hus för hus, utan kodändring — och KRAVSPEC förbjuder bilder från karttjänster, så beskrivning i ord är vägen |
| Mätdriven geometrifix (probe före/efter) | "Knasiga ytor" är omöjliga att felsöka med ögat i 3 400 hus och 2 500 vägar — proben pekade direkt på Mölndals bro, klämda projektioner och sjunkande gångyta |

## Kända skulder / öppna frågor

- **Musikskolans skylt** står på skolhuset väster om ån (gissning — OSM saknar POI:n).
  Joel ska bekräfta/flytta.
- Joel ska peka ut **hemliga stigar** i skogen som saknas i OSM (ritas då in i datan).
- Vårfotot: gräs/skog gråblekt → klasstintning kompenserar, men hösten 2025-fotot vore bättre
  om G2-området omflygs.
- Fasaderna är procedurella (inte husens riktiga) — husfakta.js är vägen att rätta dem hus för
  hus (kandidatlista i tools/husfakta_kandidater.md); promenadfoton/drönare längre fram (TODO).
- Broar: Gunnebogatans bro (NV) och cykelbanan vid Mölndals bros västra landfäste har kvar
  1–2 m-steg; E6:ans broar saknar vägbana (`motorway` ej i ROAD_W); 20 tunnelvägar ritas på ytan.
- Ljudlandskapet är minimalt (syntetiska skott, forsbrus) — punkt i backloggen.
- `updateWaves` heter kvar så trots att vågorna är borta (befrielseläget) — omdöp vid tillfälle.

## Deploy & repo

GitHub: `KytioisaCat/kvarnbyn-fps` (Joels **privata** konto — inte jobbets, aldrig GitLab).
Push till `main` → GitHub Actions → Pages: https://kytioisacat.github.io/kvarnbyn-fps/
Licensfrågor för publicering: se DEPLOY.md (löst 2026-07-08 i och med Lantmäteriet-bytet).

## Basvakter efter allierade förluster (2026-11-04)

Den första truppen har tre guard och sex assault, men förstärkningsloopen gav
alltid assault. Riktiga hit-/dödscallbackar och den ordinarie45s-timern visade
att3stupade vakter ersattes med3anfallare: efteråt0vakter/9anfallare.

Nu räknar `game.gd` levande vakter när förstärkningen anländer. Saknade vaktplatser
fylls först, därefter anfallare, upp till samma totala truppstorlek. Överlevande
soldaters roller ändras inte. Vaktmålet är fortfarande basC via `cap_target_for`.
Ingen ändring av antal, intervall, fiendetryck, skada eller soldattaktik. Rättningen
kan påverka hur bra basen försvaras; en mänsklig omgång behövs fortfarande för tempo.
Debugtillståndet anger nu allied_guards för framtida omgångsdiagnostik.

`verify_allied_roles.gd` använder riktiga GameManager/soldater/dödshändelser och
förstärkningstimern i pausad värld. Den provar vakt-/anfalls-/blandade förluster,
heltruppsförlust, oförändrad väntetid, återstart, måletC samt olika kvoter.
`--guards-export-check` prövar riktiga döds-/timerhändelser i release-appen.

## GitHub Pages: separata bygg- och publiceringsjobb (2026-11-04)

Push44fd1f5 byggde och laddade upp sajten, men deploy-pages såg tillfälligt inget
paket. Omkörningen skapade i stället två likadant namngivna paket och nekades.
`.github/workflows/deploy.yml` delar därför på build/deploy med needs:build.
Paketnamnet innehåller byggförsöket och skickas som jobboutput till deploy. Vid
omkörning av enbart deploy behålls det lyckade byggjobbets paketnamn, även när
run_attempt ökar. Samma actions-versioner, behörigheter och v1/v2-innehåll som förr.
Det påverkar inte Godot-appen, som levereras lokalt.

Primärunderlag: körning41896520364, uppladdningskvitto/paketlista samt
https://docs.github.com/en/pages/getting-started-with-github-pages/using-custom-workflows-with-github-pages .

Verifierat i riktig körning41897151036: både hela kedjan och omkörning av enbart
deploy lyckades. Underlag i `v2/kvarnbyn/evidence/pages-deploy-check-2026-11-04.json`.

Sista dokumentationspushen (körning41897550441) verifierad grön i försök3.
Försök1–2 fick ett kvarhängande Pages-serverlås för den redan avslutade föregångaren;
GET sade succeed och cancel nekades som finished. Ingen mer kodändring krävdes.
Slutkvitto: `v2/kvarnbyn/evidence/pages-final-check-2026-11-04.json`.

## Botens rensningspatrull (2026-11-04)

Testspelaren använde alltid bas C som gångmål när alla zoner var egna. Nu väljer
`bot_patrol.gd` en representativ riktig navnod per 65 m-ruta i största anslutna
vägnätskomponenten. Närmaste obesökta mål besöks först. Efter ett helt varv får
punkterna besökas igen. Boten tar fortfarande C/B/A och avbryter patrullen vid
basanfall eller återerövrad zon. Synlig strid har samma prioritet som tidigare.

Patrullens API tar bara navigeringsgrafen, spelarens position och aktiv gångtid.
Inga osedda fiendepositioner styr målen. Efter 14 sekunders stillastående under
patrullgång provas nästa mål. Rörelse i en omväg räknas som framsteg; sjunkande
fågelvägsavstånd krävs inte. Efter omgången får slutrapporten ange återstående
fiender för felsökning, men dessa uppgifter går aldrig tillbaka till navigatorn.

`verify_bot_patrol.gd` provar riktiga zonmål/grafvägar samt simulerade ankomster
för alla representativa noder. Dessa är inte gångbevis. Helomgången i release-appen
prövar sedan den faktiska spelarkapseln. `--bot-seed=N` kan sätta slumpfrö före
omgångsstart; frö ensamt garanterar inte identiska fysik-/tidsförlopp. Vanlig manuell
spelstart ändras inte. Inga spelregler eller allierades/fienders AI ändras här.

## Helskärmens 3D-budget och Joels igenkänningsdom (2026-11-06)

Joel underkände flytet och byggnadernas igenkänning. Tidigare stationära FPS-prov
är inget godkännande av hans upplevelse. Native vridprov visade en viewport på
4763×2990px i helskärm; samma normalbild gick från31till72bilder/s med en2,07Mpx
3D-budget. `refresh_render_scale()` använder faktisk viewporttexturstorlek och
uppdateras vid storleks-/kvalitetsändring. UI påverkas inte; touch behåller sin
befintliga basbudget. Tidiga stora bildstopp är fortfarande oförklarade.
`profile_game.gd` ger native bildtider och verkliga pixelmått; ingen GPU-tidsproxy.

Husinventeringen visar8egna modellvägar av381, inte8godkända riktiga hus.
Hus/kvarter med fasader och tak är huvudspåret före mer botarbete. Se
HUSSTATUS-2026-11-06.md och RESULTAT-FLYT.md i v2/kvarnbyn.

## Rörelsereferens: Prawn-gripkrok i Subnautica 1 (2026-11-08)

Joel vill återskapa känslan av infäst krok som vevar in automatiskt, sned löpning
som bygger fart/sving, därefter hopp och släpp med bibehållen fart. Kvarnbyns korta
stadsetapper är skalan; Prawn-dräktens jetboosters är inget krav. Ticket **RÖR-01**
i KRAVSPEC.md beskriver funktionen. Joel har uttryckligen beställt den; fartbygget
är avsiktligt önskvärt oavsett hur det uppstod i originalet.

Förstahandskälla: Ubensteins [Prawn School, februari 2019](https://forums.unknownworlds.com/discussion/155620/prawn-school-for-everyone-that-doesnt-use-it-because-it-is-slow-50-100-meters-per-second-slow).
Punkt 2 beskriver acceleration vid gång med infäst krok, särskilt framåt kombinerat
med sidled, följt av hopp från gångbar mark. Guiden diskuterar även släppögonblick
och slingshot. De extrema fartpåståendena är författarens, inte våra mätningar.
Guidens egna videolänkar: [The Science](https://www.youtube.com/watch?v=7k362SayYyQ)
och [The Concept](https://www.youtube.com/watch?v=U1H-cxs-5nY). Länkarna uppslagna;
ingen bildruta/video granskad i denna research.

Oberoende förstahandsbeskrivning: DeFragged, 3 februari 2018, i
[The prawn suit isnt fun](https://steamcommunity.com/app/264710/discussions/0/1700541698696170114/)
beskriver att fästa kroken åt sidan, gå framåt i önskad färdriktning och släppa
efter fartbygget. Det stödjer sned infästning/sving och bevarad fart vid släpp.
Spelarens egna fysikförklaringar är inte verifierad motorimplementation.

Designhypotes för vårt prov: låt invevning tillföra energi, sidostyrning bygga
rörelse runt fästpunkten och behåll hastigheten genom hopp/släpp. Ersätt inte
hela hastighetsvektorn med en riktning mot kroken eller vanlig löpfart. Börja med
fysikbaserad sving/indragning och utvärdera om mer hjälp behövs för den önskade
känslan. Fartbygget ska komma ur spelrörelsen; exakt tangentkombination ska inte
ensam utlösa en bonus. Detta är ett förslag, inte belägg för Subnauticas kod.
Källorna är känsloreferenser; att fastställa originalets interna orsak är inte en
förutsättning för funktionen.

### Implementationsval för RÖR-01

`grapple.gd` fäster via kameraray mot världens kollisionslager 1, högst 42 m bort.
Håll höger musknapp för indragning, släpp för frikoppling. Linan vevar 9 m/s; en begränsad
inåtriktad acceleration och en mjuk längdkorrigering drar kroppen. Spelarens
normaliserade rörelse projiceras längs svingens tangent, så samma regler gäller
alla styrvinklar. Minskad faktisk radie stärker tangenthastigheten. Energin
kommer avsiktligt från vinsch/styrning; detta är en spelmodell. Krokfart högst
30 m/s. Vanlig löpning behåller sina tidigare värden.

`player.gd` använder ett momentumläge från första infästning. Hopp/släpp behåller
horisontell fart och luftstyrning lägger bara till rörelse upp till styrfarten i
sin riktning. Markkontakt bromsar gradvis, långsammare vid hukning. Befintlig
raket kan fortfarande användas utan att skriva över slungningens sidofart.
Alla förflyttningar går genom riktiga `move_and_slide()`; linan teleporterar aldrig
kroppen. Krokens obstruction-ray bryter linan vid nya hinder, utan repomslag kring
hörn. Karta/paus, död, flygtest och omplacering släpper kroken. Höger musknapp måste släppas
och tryckas igen efter avbruten lina.

Egen tunn 3D-lina och fästmarkör samt avstånd/fart och svenska styrtips i overlay
fungerar i både promenad och strid. Inga nya bild-/modelltillgångar laddas ned.
`verify_grapple.gd`/`grapple_check.gd` provar verklig kapsel, tangenthändelser,
rak/sneddad dragning, hopp/släpp, kedjning, vägg/golv och livscykel. Inbyggda
`--grapple-export-check` kör även ray/dragning mot ett riktigt hus vid Gamla torget
och verklig kart-/paushantering i release-appen. Det är kontrollerade prov,
inte en människas spelomgång eller ett godkännande av känslan.

Verifierat 2026-11-08: 22 fixturkontroller vid vardera 30/60/120 Hz. Vid 60 Hz gav
0,8 s indragning efter ansats 10,45 m/s rakt och 25,21 m/s med sned styrning;
17,78 m/s horisontellt före/efter luftsläpp. Olika fysikfrekvenser ger något olika
kurvor (sned fart 24,60–25,87 m/s), samma beteende. Provet använder mark, vägg,
kapsel och verkliga tangenthändelser; värdena är inga generella löften för alla
stadens situationer. Världs-GLB, kartbild, game.json och nav.json är byteidentiska
med föregående leverans. Fulla byggkedjans nya sista loggläsning föll först på
inflätad stderr-varning; nya krokprov sparar nu stdout/stderr åtskilda.

Knappval 2026-11-08: Joel flyttade kroken till höger mus för att kunna använda
WASD fritt under sving. Siktläge flyttat till håll Q; höger mus utlöser inte ADS.
Instruktioner och prov använder riktiga mushändelser för fäste/släpp.

## RÖR-02: justerbar rörelse och Joels första kalibrering (2026-11-08)

Joel bedömer att effekterna finns men vill sänka indragningen och bromsas
långsammare efter landning. `movement_settings.gd` är nu enda källan för 24
rörelsevärden, med standard/min/max/steg/enhet/förklaring. Varje spelare har ett
eget paket; `player.gd` och `grapple.gd` läser det direkt i fysiksteget. Inga
gamla fasta rörelsekonstanter skriver över menyvärden. Fasta kollisionsmått,
kamerans ögonhöjd och testflygningens fart är inte del av kalibreringsmenyn.

Nya standarder: reel_speed9→6m/s, pull_accel32→20m/s², rope_catchup7→4m/s,
ground_drag9→3,5m/s² och crouch_drag4→1,5m/s². Svingacceleration19m/s²,
farttak30m/s och räckvidd42m bevarade. Luftmotstånd0 bevarar horisontell fart;
ett högre menyvärde använder exponentiell dämpning efter släpp. Utan WASD
bromsas momentum med valt markvärde ända till stillastående, utan den tidigare
snabba övergången till vanlig gångbroms vid cirka4,4m/s. Med WASD går rörelsen
tillbaka till vanlig gång när överfarten är borta.

`movement_panel.gd` visar fyra flikar i befintligt grönt/mässingsfärgat UI.
Esc öppnar denna vy direkt under omgång; en knapp tar fram övriga inställningar.
HSlider och sifferfält är två vyer av samma värde, med förklaringar och enheter.
Sifferfält använder LineEdit med en separat enhet; Enter, fokusbyte och Esc
applicerar texten. Punkt och svenskt decimalkomma accepteras. Vid Esc appliceras
pågående sifferfält före sparning.
Sparning är fördröjd0,35s efter ändringar och sker dessutom när menyn stängs.
Fartmätaren visar horisontell m/s och km/h samt Mark/Luft/Gripkrok.

Normal värld laddar `user://movement.cfg`; profilen sparas lokalt och committas
inte. Okända värden ignoreras, kända tal begränsas till tillåtet intervall och
icke-finita tal avvisas. Automatiska flaggor, --no-movement-profile och verify_-
skript laddar/sparar inte Joels profil. Meny-/sparproven använder unika temporära
filer och återställer denna isolering. Återställning påverkar hela uppsättningen;
kopieringsknappen skriver svenska namn, tal och enheter till urklipp vid klick.

`movement_check.gd` provar riktig Esc-paus/återgång, alla reglage/sifferfält,
decimaltal vid Esc, profilretur och faktisk kapselrörelse med samma värdepaket
som menyn redigerar. Jämförelser av indragning, sidostyrning, farttak, markglid
och luftmotstånd är funktionella prov; Joels speltest avgör slutvärdena.

## Två parallella arbetsflöden (2026-11-08)

Joel vill kunna arbeta med spelkonfiguration/spelkänsla och karta samtidigt.
`ARBETSFLÖDEN.md` formaliserar Spel, Karta och Integration. Arbetsspåren har egna
worktrees/grenar, byggutdata och uppgiftsloggar. Integratören äger centrala
statusdokument och main/Joels spelapp. Det gäller när parallellt arbete används;
vanliga ensampass har kvar ordinarie dagbok. Inga nya chattar eller worktrees
startades när arbetssättet dokumenterades.

En faktisk koppling togs bort: balanseringsdelarna i `site.py` flyttades till
`v2/kvarnbyn/config/gameplay.json`. Spelspåret kan nu ändra antal, förstärkningar,
HP, vapen-/soldatsiffror och fångsttakt utan att redigera kartbyggaren. Kartspåret
äger fortfarande zon-/spawn-/infallslägen. `site.py` kombinerar de två källorna
till oförändrat runtimeformat. Riktig körning med --stage-dir gav byteidentiska
game.json, nav.json och site.json; `evidence/workflow-separation-2026-11-08.json`.
Inga aktiva världsfiler eller den nybyggda rörelseappen ändrades av separationen.

Gemensamma kopplingspunkter (world/overlay, import/export, projektinställningar,
byggkedja och dataformat) samordnas; en skrivare åt gången per reserverad ändring.
Genererade JSON-filer tas fram från sammanförda källor vid integration i stället
för att två spår konkurrerar om dem. Stora lokala världspaket identifieras av
källcommit/hashar och kopieras till egna skrivbara mappar. Att dela en symlänkad
assets- eller importcachemapp ger ingen arbetsisolering och är därför inte
arbetsmodellen. Avsikten är färre text- och beteendekonflikter, inte en garanti
att ändringar av geometri och spelregler aldrig behöver testas ihop.


## Berg, hällar och kartlagda låga murar (2026-11-08)

Första kartpasset enligt Joels platsminne och förtydligande: klippfasaden som
syns över villorna från spawn vid övre Görjelycksgatan prioriteras. Lilla
Glasberget mellan Franckegatan/Åldermansgatan är ett annat, mindre område.
Större delen av Glasberget ligger i kulissen; spelgränsen har inte utvidgats.
Referenser, osäkerheter och faktisk bildgranskning i
`v2/kvarnbyn/reference/glasberget/README.md`. Sommarbilder skymmer delar av
bergväggen med vegetation; de belägger inte hela den exakta klippkonturen.

`terrain_cover.py` kombinerar rå DTM-lutning, marktäcke och tre mjuka, uppskattade
områdesmasker. Väg-/åskärningens konstgjorda lutning används inte som bergbevis;
klassad byggd mark dämpar berg. Samma kontinuerliga fält samplas på samtliga
terrängmeshars vertexhörn, exporteras explicit som GLB COLOR_0 och läses av
`terrain_cover.gdshader`. Berg projiceras på tre världsaxlar och två texturskalor,
med normaldetalj, för att undvika top-down-utdragning och skarpa materialrutor.
Material är befintlig CC0 `rock_01` + gräs, inte fototexturer hämtade från Maps.
Ingen ny terränghöjd, markskärning eller allmän kollisionsförändring ingår.

`terrain_details.py` bygger två befintliga OSM `wall`-linjer, w90143431 och
w92331953, som låga stenmurar med samma synliga och kolliderande geometri.
Planläget kommer från kartdata; bredd0,42m och synlig resning0,6–1,45m är
uppskattade. Fot/överdel följer befintlig mark på båda sidor. Linjerna skär
inte nuvarande vägbuffertar, men verkliga grind-/trappöppningar är inte inmätta.
Inga påhittade höga terrassmurar. Grundformen, sprickor och vegetationsavsatser
behöver ett senare avgränsat plats-/modellpass; detta är bara första läsbarhetspasset.

Artefaktprovet jämför alla8472befintliga meshars expanderade triangelpositioner
+ transform mot tidigare accepterad GLB: alla identiska, bara två murmesh och
två kollisionsmesh nya. Båda höjdfälten/övriga site-fält och spel/nav/kartdata
bevarade. `verify_terrain.gd` provar även levererad import, texturberoenden,
vertexvikter och272tvåsidiga murstrålar; muren isoleras från jord som avsiktligt
kan täcka översidan. Byggkedjan kräver detta prov. Verkliga gång-/kapsel-/krokprov
kompletterar artefaktkontrollen. Bildproven använder samma fem kameror före/efter
samt två extra från startområdet efter Joels förtydligande.


## Civila personliga NPC:er — NPC-01 (2026-11-08)

Joel valde Lars Gahrn, Per Andersson, fiktiva Ronny Jönsson och lade till Linnea
Rönnqvist från Nyhetsshowen. Fyra skyddade civila på Gamla torget, egna stiliserade
kroppar/kläder/huvuden: Lars lång/mycket smal, Per normalbyggd, Ronny rundlagd med
mage, Linnea kvinnlig siluett. Inga soldatmesh eller vapen återanvänds. Kroppsmått
är konstnärliga uppskattningar enligt Joels riktning, inte uppmätta personmått.
Första gestaltningarna behöver Joels igenkänningsbedömning och fortsatt finform.

Urvalsunderlaget `reference/npc/candidates-2026-11-08.json` under v2/kvarnbyn
innehåller45verkliga personer +fiktiva Ronny efter Linneas tillägg; fyra valda.
Linnea är uttryckligt tillval, ingen verifierad Mölndalskoppling påstås. Källor
skiljer född/uppvuxen/bosatt/verksam och stad/Lindome/Kållered. Inga privata
hemadresser används; de fiktiva spelplaceringarna är inte biografiska uppgifter.
Fem nedladdade/granskade referensfoton och deras URL/hash/observationer dokumenteras
separat i `reference/npc/selected-civilians-2026-11-08.json`. Fotona ligger endast
lokalt i `v2/.tools/kvarnbyn-civilians-20261108/references/`; de ingår inte som
foton eller texturer i spelet och deras originalrättigheter påstås inte vara fria.

`blender/build_civilians.py` bygger fyra separata GLB med egen geometri/material,
16-bensrigg och Idle/Walk/Talk/Wave/Startle. `civilian_roster.gd` äger de fyra
personernas plats, korta promenadsträcka, takt och påhittade spelrepliker. Inga
verkliga citat eller klonade röster. `civilian.gd` äger fysik/animation/reaktioner,
`civilian_world.gd` spawn/interaktion/UI. Världens GLB och geografiska metadata
byggs inte om för NPC:er; vymenyn får fyra runtime-genvägar till personer.

**Skyddad civil är ett första implementationsbeslut:** egen grupp/lager8,
inte soldier-team, allierad/fiendepool, AI-mål, zontagare eller hälsa/skade-API.
Spelarens skott stannar med civilreaktion/varning, utan blod, träffmarkör eller
poäng. Soldatens sikt- och mynningsstrålar omfattar8 och avstår om civil skymmer.
Spelarkapseln omfattar8 så personer inte blir spöken; NPC:er undviker klippor och
hinder och korta promenader provades på torgets hårdgjorda ytor. Krok använder
bara världslagret1 och kan inte fästa på personer. Dessa regler gör civila tydliga
och skyddade utan att bygga nya stridsmål eller straff-/uppdragssystem.

Titta inom3,8m och tryck **E** för en kort textreplik. Ray mot1|8 kräver fri sikt;
namn/Civil och Prata visas vid fokus. Civilhjälpen ersätter allmän krokhjälp i
samma yta. UI uppdateras även när trädet pausats för att döljas i menyn; aktörer
är PAUSABLE. Död/paus/karta/inaktiv spelare stoppar interaktionen, omstart skapar
inte dubbletter. Kroken är kvar på höger mus och sikte på Q.

29 riktiga stadsprov i `civilian_check.gd`, verify-wrapper och
`--civilian-export-check`: import/animation/kroppar, markgång, fysisk E, sikt/hinder,
pausad UI, riktiga kropp-/huvudskott utan skada/blood/score, soldatblockering och
omstart. Exporten måste uttryckligen lista fyra modellresurser; enbart skriptets
preloads räckte inte med dagens resursfilter. Byggkedjan bygger dem och kräver
civilprov i editor/release. Native Forward+-bilder och jämförelse med soldat
granskade. Evidens i `evidence/civilian-*.json` och lokal `evidence/civilians/`.

Joel betonar att detta är ett passionsprojekt där det är fritt att byta mellan
roliga deluppgifter. Oavslutade förbättringar förs i backloggen; en äldre föreslagen
byggordning begränsar inte hans senare prioriteringar.


## Gaturundor: gemensamt hus-/vägunderlag (2026-11-08)

Joel vill nu iterera olika områden mot faktiskt granskad Street View tills
agentens tillgängliga tokens tar slut. Spara fungerande delpass, bygg verifierad
app och fortsätt andra kvarter; lämna ingen otestad stor ändring som enda leverans.

Första diagnosen:52råa väg-buffert/hus-par innebar inte52ritade fel. Site.py
klippte redan bort OSM-fotavtryck. Kontroll av färdiga trianglar fann12intrång,
cirka21,9m², i hus som byggaren förstorat till omslutande rektanglar. Därför måste
husmodell, kollision och markklippning använda samma kontur. OSM-husens läge är
inte automatiskt fel eller rätt; varken vägar eller hus flyttas på ren förmodan.

`interpret.py` bevarar nu originalkonturen när dess rektangelförenkling skulle
blockera ett vägstråk (13hus). `houses.py`/`cottage_details.py` klipper tidigare
antaget sadel-/valmtak mot den konkava konturen och undviker en ogrundad platt
ersättning. `site.py` klipper mot `build_footprint_xz`, samma kontur som kollideraren.
Inga ursprungliga huspositioner har flyttats i detta pass.

`reference/vag-hus/reviews.json` innehåller faktiska panoramor/datum/observationer
och separat märkta uppskattningar. Torget/Kvarnbygatan är brett och lämnades;
Götaforsliden17/18, Royens1 och västra gatuhuset vid Franckegatan fick fyra
fasadpass. Material, fönsterkaraktär och vissa nivåer rättade; dolda sidor,
entréplattformar, tak/delvolymer är fortsatt uppskattade eller kvarstående.
Inga Street View-pixlar distribueras.

Tre lokala smalgatupartier har uppskattade bredder2,7/3,2/3,0m. `road_layout.py`
bär höjdoberoende sidoförskjutning och mjuka breddövergångar; samma korridor
används för vägbana, markbearbetning, trottoarer och kartlinjer. Varje flyttad
OSM-knut följer alla anslutna vägar, inklusive en infart i detta pass. Nya
övergångspunkter har `node_ids:null`; ursprungliga koordinater/knutar sparas i
`source_line_xz`/`source_node_ids`. Runtime-navformatet är oförändrat; ingen
kvarvarande navkant går genom husens insida i kontrollen. Sidoförskjutningar är
visuella uppskattningar, inte inmätning eller uppladdade kartändringar.

`street_setts` och `street_edges` har samma färdiga höjd som körbanan (+.03),
inte gångbanans högre lager. Granitbården är cirka28cm enligt bildtolkning.
Materialbytet skapar ingen extra fysiknivå. Map_image känner samma ytägande och
breddprofiler. Spelbalans/rörelse/civila/deras GLB:er är bevarade med filhashar.

`verify_layout.py` läser verklig site och levererad GLB:381hus/352vägar,
alla primära väg-/gångtrianglar matchar site och synlig/kollisionsgeometri.
Utökad kontroll omfattar författade gångytor, trappor och brodäck. Nullrapport
för intrång gäller den kontrollerade kärnan och dessa byggda ytor, inte ett
allmänt påstående om varje fasad/terrängdetalj. `road_review_checks.py` ger nio
markpunkter, tre stråk åt båda håll och tre husstopp, provade med riktig spelare
via verify_roten. Ny `road_check.gd`/`--road-export-check` ger19 motsvarande
kapsel-/golv-/väggprov i det färdiga paketet; ny flagga gör agentkörningen tyst
och hoppar över Joels rörelseprofil. Rebuild kräver båda grindarna.

Native före/slutbilder med samma fem kameror och faktisk releasebild granskade.
180globala gångpunkter, äldre plats-/spelprov och två seedade botrundor körda.
Seed108nådde600s med B/C egna;109förlorade220,2s. Ingen balansjämförelse eller
seger hävdas. Källa/rålogg/uppskattning/leveransmanifest hålls separata.


## Gångbara tak och separata gaturundor (2026-11-09)

Lokala `blender/roof_collisions.py` kompletterar synliga tak/kupor/skorstenar
före Kit.finish. Takplanet självt ger fysisk gångyta; inga osynliga lådtak och
ingen global ökning av spelarens lutningsgräns. Exakta redan kolliderande
polygoner dupliceras inte. Bakgrundshus utanför spelområdet undantas.
GLB-kontroll jämför faktisk synlig uppåtvänd takgeometri med kollisionsytor,
inklusive alternativ tesselleringsdiagonal på samma plan. Gemensamt runtimeprov
provar riktig kapsel och krok på15tak i editor/release. Båda är rebuild-grindar.

Flera avgränsade `reference/*/reviews.json` kombineras av interpret; dubbla
hus-/väg-id stoppar bygget. Endast deras vyfiler används som nya gaturundor,
inte andra platsprovs olika views-scheman. Observerade grusverger är egen yttyp
med samma mark-/kollisionshöjd; kartan läser samma mesh. G18:s observerade
asymmetriska dörrposition stöds av street_bays_m/street_door_index. Mått förblir
visuella uppskattningar. Delvolymer med osäkra tak får inga svävande vindsfönster.


## G18:s entréyta (2026-11-09)

`reference/gotafors/entrance.json` håller observerade drag och uppskattade mått.
`gotafors_details.py` bygger samma synliga/fysiska plattform, vilplan, steg och
räcke. `site.py` skär bort asfalt/markband under stödet utifrån samma källmått;
vägjusteringen används även för karta/nav. Ett separat metadatafält med riktiga
golv-/kapsel-/räckesprov levereras i world_meta. RoadCheck är parameteriserad
för detta: plana gator har kvar25cm transienttolerans, trappor35cm, båda måste
sluta på riktig mark med <16cm vilohöjdfel. Detta ändrar ingen spelarfysik.
`--entrance-export-check` är tyst och ingår i rebuild/releasegrindarna.

Kameror provas mot kolliderande byggnader; en Street View-punkt/uppskattad
sidoförskjutning får inte okritiskt sätta granskningskameran på ett tak.
Entrégenvägen använder nu övre gatans panoramapunkt. Valfri FOV i bildfixturen
gör att samma trånga gaturum kan jämföras från identiska före-/efterkameror.
