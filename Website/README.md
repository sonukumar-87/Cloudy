# Cloudy! · One voice. Four windows.

Open [index.html](index.html) on your Mac. This is an illustrated introduction to Cloudy. Playing it never activates a microphone, controls desktop apps or makes a model request. Both the artwork and the fonts load locally.

![The three scenes of Cloudy](cover.webp)

The three scenes start automatically in view and repeat on a ten-second cycle. **Stop comic** or Escape ends the loop. **Replay comic** plays a single pass. A hidden tab or an offscreen comic suspends the timer. Tap a panel to play its scene again. Use the pause button to freeze both the animation and the story timer, or press Escape to dismiss the speech bubble. With Reduce Motion on, the comic waits for input and uses still panels. The LinkedIn button opens [Sonu’s profile](https://www.linkedin.com/in/sonu-k-99a860354/).

**How it works** stops the comic and jumps to **Cloudy on Mac**. Try the example requests in the Mac app, or open the [full settings screenshot](assets/cloudy-settings.webp) at full size. **Back to comic** returns to the cover. Both links work with the keyboard.

Cloudy runs on Apple silicon with macOS 26 or later. Open [Get Cloudy](index.html#get-cloudy) for the source ZIP, a Git clone command, the build steps and a first task. Follow the [Mac setup guide](https://github.com/sonukumar-87/Cloudy#build-on-your-mac) to build the app. In Cloudy, open **Settings → Agents → Work in the background** to give a task to one open window. Up to four windows can work at once, one per app.

## Knight Shift

Watch [Knight Shift](assets/knight-shift.mp4) near the bottom of [the site](index.html#knight-shift). Turn on English captions in the video controls. The 50-second film begins with one glass pointer circling a Mac. Cloudy appears, winks, and introduces the model picker and the Guide and Background modes. A club poster comes together while Cloudy solves a chess puzzle and marks the board. The camera follows the pointer out of the display into an ink illustration.

The demo combines staged AppKit windows with actual Cloudy views, a locally verified Stockfish line and Cloudy’s drawing renderer. The example uses a prepared position and edited timing. It is not a live speed benchmark. The opening, mascot and outro use Blender. The narration uses an AI voice. The music is “It’s Love” by Michael Ramir C. from Mixkit.

Open the site locally or serve this folder. The player waits for a click, pauses on return to the comic and offers replay when the film ends. The English track lives in [knight-shift.en.vtt](assets/knight-shift.en.vtt). The matching inline copy in comic.js is for browsers that restrict local subtitle files.

## Files

* [index.html](index.html) contains the layout and inline motion paths. [cloudy.css](cloudy.css) contains the panel layout, typography and animation timing. [comic.js](comic.js) controls playback, focus, tab visibility and the celebration.
* [Fredoka](fonts/Fredoka-OFL.txt) and [Knewave](fonts/Knewave-OFL.txt) are bundled with their SIL Open Font Licenses.
* [cover.webp](cover.webp) is an animated preview for GitHub. The site loads the separate images in [assets](assets/) to avoid downloading the preview.
* [Cloudy settings](assets/cloudy-settings.webp) shows the complete Mac view with sample data. The [three-panel guide](assets/cloudy-guide.webp) combines illustrations and examples of the interface.

## Check the layout

With Chrome and Node available, run these commands from the repository root. Skip the first command if Playwright Core is already installed in `.build/site-test`.

```sh
npm install --prefix .build/site-test --ignore-scripts --no-audit --no-fund playwright-core@1.66.0
node Website/test.cjs
```

The test opens the local page in a fresh headless Chrome session. It checks 12 viewport sizes, including landscape phones, and saves screenshots in `.build/WebReview`. It checks image loading, link destinations, keyboard navigation, comic playback, pause, replay, Escape, panel taps and reduced motion. External links are checked without visiting them.

Run `node Website/film-test.cjs` from the project root to check local playback, captions, seeking, keyboard replay and pause on return. It uses the same Playwright installation as the layout tests.

The [receipt example](index.html#try-cloudy) uses three native radio controls and an illustration. The numbers come from a sample grocery receipt. The example works with a keyboard and with JavaScript disabled. [Common questions](index.html#questions) cover provider choices, privacy, the mouse, stopping and MCP.

Run `node Website/setup-test.cjs` for download links, command copying and fallback behavior. Run `node Website/example-test.cjs` to check the example at 15 window sizes, with and without JavaScript.
