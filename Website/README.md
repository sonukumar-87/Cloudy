# Cloudy! · Speak or type a task.

Open [index.html](index.html) in a browser. This illustrated guide covers Preview 5 for Mac, Windows and Linux. Playing it never activates a microphone, controls desktop apps or makes a model request. Both the artwork and the fonts load locally.

![The three scenes of Cloudy](cover.webp)

The three scenes start automatically in view and repeat on a ten-second cycle. **Stop comic** or Escape ends the loop. **Replay comic** plays a single pass. A hidden tab or an offscreen comic suspends the timer. Tap a panel to play its scene again. Use the pause button to freeze both the animation and the story timer, or press Escape to dismiss the speech bubble. With Reduce Motion on, the comic waits for input and uses still panels. The LinkedIn button opens [Sonu’s profile](https://www.linkedin.com/in/sonu-k-99a860354/).

**Watch film** in the header jumps to the 50-second player. Choose **Watch Four Moves** to start, or use Tab and Enter. **How it works** stops the comic and jumps to **Cloudy on Mac**. Try the example requests in the Mac app, or open the [full settings screenshot](assets/cloudy-settings.webp) at full size. **Back to comic** returns to the cover. Both links work with the keyboard.

The cover offers three direct [Preview 5](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.5) downloads. The [installation guide](index.html#get-cloudy) includes a checksum for each file, a tagged source archive, platform limits, first requests and voice setup. The comic and film illustrate the Mac app.

* **Mac** requires Apple silicon and macOS 26 or later. Open the DMG, drag Cloudy to Applications, eject the image and open the installed copy. Apple hasn’t verified this preview. See [Apple’s guidance](https://support.apple.com/en-us/102445) if macOS blocks it.
* **Windows 10/11 x64** uses a standalone, unsigned EXE.
* **Linux x64** targets Ubuntu 24.04 on X11. Extract the entire tar.gz archive and run `./Cloudy/Cloudy`. Wayland has limited controls.

The [Mac guide](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.5/CLOUDY.md) explains Smart routing. The [Windows and Linux guide](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.5/Portable/README.md) covers Native commands, supported editors, planners and voice options.

## Four Moves

[Watch the film](assets/four-moves.mp4) or [open the player](index.html#four-moves). A four-move defeat leads to a Friday rematch. Cloudy plays a practice position, splits a $54 bill twelve ways, marks the calculation, checks the calendar and drafts an invitation. The host switches between local and hosted model options.

This 50-second animation (1080p60) combines sample documents and Cloudy views with staged controls, a prepared chess position and edited timing. It illustrates the workflow. See [benchmarks](../BENCHMARKS.md) for measured performance. The animation and edit use Blender, the narration is AI-generated in VoiceStudio, and the instrumental is “It’s Love” by Michael Ramir C. from Mixkit.

The player waits for a click, pauses on return to the comic and offers replay when the film ends. The [English captions](assets/four-moves.en.vtt) contain 22 cues, including music. A copy in `comic.js` supports browsers that block local subtitle files.

## Files

* [index.html](index.html) contains the layout and inline motion paths. [cloudy.css](cloudy.css) contains the panel layout, typography and animation timing. [comic.js](comic.js) controls playback, focus, tab visibility and the celebration.
* [Fredoka](fonts/Fredoka-OFL.txt) and [Knewave](fonts/Knewave-OFL.txt) are bundled with their SIL Open Font Licenses.
* [cover.webp](cover.webp) is an animated preview for GitHub. The site loads the separate images in [assets](assets/) to avoid downloading the preview.
* [Cloudy settings](assets/cloudy-settings.webp) shows the complete Mac view with sample data. The [three-panel guide](assets/cloudy-guide.webp) combines illustrations and examples of the interface.

## Sharing Cloudy

The 1200 × 630 [link preview](assets/cloudy-share.jpg) uses the same three panels, wordmark and typefaces as the cover. To update it, edit [share-card.html](share-card.html) and run `node Website/share-card.cjs` with the same Chrome and Playwright setup as the tests. Only the resulting JPEG goes to the production site.

## Check the layout

With Chrome and Node available, run these commands from the repository root. Skip the first command if Playwright Core is already installed in `.build/site-test`.

```sh
npm install --prefix .build/site-test --ignore-scripts --no-audit --no-fund playwright-core@1.66.0
node Website/test.cjs
```

The test opens the local page in a fresh headless Chrome session. It checks 12 viewport sizes and 291 live resizes, including landscape phones, and saves screenshots in `.build/WebReview`. It checks image loading, link destinations, keyboard navigation, comic playback, pause, replay, Escape, panel taps and reduced motion. External links are checked without visiting them.

Run `node Website/film-test.cjs` from the project root to check local playback, captions, seeking, keyboard replay and pause on return. It uses the same Playwright installation as the layout tests.

The [receipt example](index.html#try-cloudy) uses three native radio controls and an illustration. The numbers come from a sample grocery receipt. The example works with a keyboard and with JavaScript disabled. [Common questions](index.html#questions) cover provider choices, privacy, the mouse, stopping and MCP.

Run `node Website/setup-test.cjs` to check that the DMG, EXE, tar.gz, checksums, source, release notes, setup guide, benchmarks and MCP links all point to the same preview without visiting them. It checks the installation steps and FAQ at 18 viewport sizes with the answers closed and open, with and without JavaScript. Set `CLOUDY_TEST_OUTPUT` to choose the screenshot directory for either layout suite.

Run `node Website/example-test.cjs` to check the example at 15 window sizes, with and without JavaScript.
