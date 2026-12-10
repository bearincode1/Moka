# Site screens

How the pictures in `site/screens/` are made: Moka's own windows, captured as vector PDF and converted to SVG.

1. `ViewSnapshot.swift.txt` replaces `Sources/MokaCore/ViewSnapshot.swift` (adds the PDF capture) and
   `SiteScenes.swift.txt` goes to `Tests/MokaAppTests/SiteScenes.swift`, in a scratch copy of the repo.
2. `MOKA_SITE_SCENES=1 MOKA_SNAPSHOT_DENSITY=4 MOKA_SNAPSHOT_DIR=<dir> swift test --disable-sandbox --filter SiteScenes`
3. `swiftc -O -swift-version 5 PDFToSVG.swift main.swift -o pdf2svg`, then `pdf2svg --shapes site-x.pdf x.svg Moka`.
4. `svgshot.mjs` and `imgdiff.swift` compare an SVG, as a browser shows it, with the app's own PNG.

## The players

Every window on the site plays: a few states of one scene, each a real capture, in Light Roast and Dark Roast with the
page. Files are `site/screens/<scene>-<n>-<state>[-<tab>]-<light|dark>.svg`:

| Scene | Test | States |
|---|---|---|
| hero (Steps and Map) | `testHero` | the run "Fix invoice rounding" of `openspec-change`: explore, propose, gate, apply, review, tests, archive, done (`HeroState.now`: minutes since it started) |
| map | (the hero's Map frames) | the same run on its Map tab |
| gate | `testGatePlayed` | the proposal; a passage selected; a comment on it (Request changes enabled) |
| tasks | `testTasksPlayed` | the card BIL-41 in Beans, Brewing (needs approval), Brewing (running), Tasting (in review), Served |
| agents | `testAgentsPlayed<Theme><n>` | asks to run the tests; allowed and running; tests passed and the agent's answer (one test each: only the first Agents window of a test process lists its sessions) |
| finish | `testFinishPlayed` | writing the description (a held writer agent); written; Merge locally chosen |
| review | `testReviewPlayed` | the reviewer's own progress lines (context, diff, validate); the score |

The page keeps one live inline SVG per window and, going to another state, animates only what differs: parts that are
gone fade out, new parts fade in from the top down (a pane's lines one after the other), parts that only moved slide
(rows up or down a list; a block of parts that moved together, like a card going to another column, travels whole on
top and the new one shows where it lands), and the badges the app spins turn as in the app (`StateBadge`: once every
1.1 s, not under Reduce Motion). Every shape comes from a capture; only the motion between two captures is the page's.
Each player starts when it comes into view, holds each state a few seconds, has Pause and a step bar under it, and
under reduced motion only changes when asked.

1. `MOKA_SITE_SCENES=1 MOKA_SNAPSHOT_DENSITY=4 MOKA_SNAPSHOT_DIR=<dir> swift test --disable-sandbox --filter 'SiteScenes/test(Hero|GatePlayed|TasksPlayed|FinishPlayed|ReviewPlayed)'`,
   then each `SiteScenes/testAgentsPlayed<Dark|Light><1|2|3>` on its own. They write `site-<scene>-*.png/.pdf` and
   `site-<scene>…-frames.json`: per capture, in window points (origin top left) read from the views, the frames of every
   spinning `StateBadge` (`spin-N`), and for the hero the Steps and Map tabs and the gate's Approve and Request changes
   (only while enabled: Request changes needs a comment).
2. Convert each PDF: `for f in <dir>/site-<scene>-[0-9]*.pdf; do n=${f##*/site-}; pdf2svg --shapes $f site/screens/${n%.pdf}.svg Moka; done`
3. `node layers.mjs site/screens <scene> [<dir>/site-<scene>*-frames.json]` readies them for the player (run it once on
   fresh conversions, never twice): ids named by content (definitions and the text lines' `t1`, `t2`…), groups that
   only clip, place or colour split into one group per part, spinning arcs wrapped in `<g class="spin">`. For the hero it
   writes `hero.json` (the click areas). It says how many spinning arcs it found in each file (it must be all of them).
4. Check: `herocheck.mjs` drives the page in headless Chromium (desktop and phone, light and dark, reduced motion): the
   hero's gate, Approve, Map, Enter on Steps, then every other player (starts in view, moves on by itself, its step
   bar), and page errors. `playfilm.mjs <out> [light|dark] [scene]` films a player with the page's animations slowed
   down so no frame is missed; `swiftc -O mp4.swift -o mp4 && ./mp4 <out> film.mp4` joins the frames. Both need
   `CHROME_BIN` (the Playwright headless shell) and the site served at http://localhost:4173.

The editor's six themes stay plain pictures (`editor-<theme>.svg`, from `testEditor`): its theme keys cross-fade the next one
in over the one shown (a cut under reduced motion).
